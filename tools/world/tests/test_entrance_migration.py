import copy
import fcntl
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('entrance_migration', HERE / 'migrate_attack_entrances.py')
M = importlib.util.module_from_spec(spec)
spec.loader.exec_module(M)
OLD, NEW = '1' * 64, '2' * 64


class EntranceMigrationTests(unittest.TestCase):
    def setUp(self):
        self.proof = {'oldRevision': OLD, 'newRevision': NEW, 'width': 50, 'height': 50,
                      'cities': 1, 'entrances': 2, 'oldCommit': 'a' * 40, 'newFileHashes': {}}
        self.binding = {'_id': 'static-map', 'dat': {'schemaVersion': 1, 'mapRevision': OLD,
                        'width': 50, 'height': 50, 'untouchedMetadata': 17}}

    def plan(self, binding=None):
        return M.make_plan(self.proof, binding or self.binding, 'isolated_test', 27017, OLD, NEW)

    def test_plan_is_exact_single_field_cas_and_preserves_other_metadata(self):
        plan = self.plan()
        self.assertEqual(plan['compareAndSwap'], self.binding)
        self.assertEqual(plan['update'], {'$set': {'dat.mapRevision': NEW}})
        self.assertEqual(self.binding['dat']['mapRevision'], OLD)
        plan['compareAndSwap']['dat']['untouchedMetadata'] = 99
        self.assertEqual(self.binding['dat']['untouchedMetadata'], 17)

    def test_binding_mismatch_and_repeat_application_are_rejected(self):
        for field, value in [('mapRevision', NEW), ('mapRevision', '3' * 64), ('width', 51), ('schemaVersion', 2)]:
            binding = copy.deepcopy(self.binding)
            binding['dat'][field] = value
            with self.assertRaises(ValueError):
                self.plan(binding)

    def test_existing_city_and_land_conflicts_block_maintenance_apply(self):
        M.require_clean_occupancy({'playerCityConflicts': 0, 'entranceLandConflicts': 0})
        for occupancy in ({'playerCityConflicts': 1, 'entranceLandConflicts': 0},
                          {'playerCityConflicts': 0, 'entranceLandConflicts': 1}, {}):
            with self.assertRaises(ValueError):
                M.require_clean_occupancy(occupancy)

    def test_cas_failure_never_retries(self):
        calls = []
        def execute(body):
            calls.append(body)
            return {'matchedCount': 0, 'modifiedCount': 0}
        with self.assertRaises(ValueError):
            M.apply_plan(self.plan(), execute)
        self.assertEqual(len(calls), 1)
        self.assertIn('"upsert":false', calls[0])
        self.assertNotIn('replaceOne', calls[0])
        self.assertNotIn('delete', calls[0])

    def test_plan_fingerprint_changes_if_binding_or_inputs_change(self):
        plan = self.plan()
        token = M.fingerprint(plan)
        changed = copy.deepcopy(plan)
        changed['compareAndSwap']['dat']['untouchedMetadata'] += 1
        self.assertNotEqual(token, M.fingerprint(changed))
        changed = copy.deepcopy(plan)
        changed['proof']['newFileHashes']['campaign-map.lua'] = '3' * 64
        self.assertNotEqual(token, M.fingerprint(changed))

    def test_process_check_ignores_zombies_but_not_running_games(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for pid, name, state in [(1, 'skynet', 'S'), (2, 'skynet', 'Z'), (3, 'mongod', 'S')]:
                item = root / str(pid); item.mkdir()
                (item / 'comm').write_text(name)
                (item / 'stat').write_text(f'{pid} ({name}) {state} 1 0 0')
            self.assertEqual(M.running_game_processes(root), [1])

    def test_startup_fragments_obey_maintenance_and_release_after_launch(self):
        # Execute only the lease/foreground fragments with a harmless fake executable.
        # Never invoke either real startup script or the actual game binary.
        for name in ('start.sh',):
            source = (M.ROOT / 'shell' / name).read_text()
            lines = source.splitlines()
            first = next(i for i, line in enumerate(lines) if line.startswith('exec 9>'))
            lease = '\n'.join(lines[first:first+2])
            foreground = source.split('if [ "$FOREGROUND" = "1" ]; then', 1)[1].split('\nfi\n', 1)[0]
            alive = 'is_alive() {' + source.split('is_alive() {', 1)[1].split('\n}', 1)[0] + '\n}\n'
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                fake = root / 'skynet'
                fake.write_text('#!/bin/sh\necho launched\nsleep 0.7\n')
                fake.chmod(0o755)
                prefix = f'PROJECT_ROOT="{directory}"\n'
                with (root / '.world-maintenance.lock').open('a') as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    rejected = subprocess.run(['sh', '-c', prefix + lease], capture_output=True, text=True)
                    self.assertNotEqual(rejected.returncode, 0)
                    fcntl.flock(lock, fcntl.LOCK_UN)
                    script = prefix + lease + '\n' + alive + f'\nSKYNET_BIN="{fake}"\nCONFIG_FILE=unused\n' + foreground
                    child = subprocess.Popen(['sh', '-c', script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    try:
                        self.assertEqual(child.stdout.readline().strip(), 'launched')
                        acquired = False
                        for _ in range(40):
                            try:
                                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                                acquired = True
                                break
                            except BlockingIOError:
                                time.sleep(.01)
                        self.assertTrue(acquired, 'startup lease leaked into the child lifetime')
                        self.assertIsNone(child.poll(), 'lease must be released before the foreground process exits')
                        fcntl.flock(lock, fcntl.LOCK_UN)
                        self.assertEqual(child.wait(timeout=2), 0)
                    finally:
                        if child.poll() is None:
                            child.terminate(); child.wait(timeout=2)
                        child.stdout.close(); child.stderr.close()

    def test_delayed_foreground_exec_keeps_startup_lease_past_old_timeout(self):
        for name in ('start.sh',):
            source = (M.ROOT / 'shell' / name).read_text()
            lines = source.splitlines()
            first = next(i for i, line in enumerate(lines) if line.startswith('exec 9>'))
            lease = '\n'.join(lines[first:first+2])
            alive = 'is_alive() {' + source.split('is_alive() {', 1)[1].split('\n}', 1)[0] + '\n}\n'
            foreground = source.split('if [ "$FOREGROUND" = "1" ]; then', 1)[1].split('\nfi\n', 1)[0]
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                fake = root / 'skynet'
                fake.write_text('#!/bin/sh\necho launched\nsleep 0.7\n'); fake.chmod(0o755)
                delayed = root / 'delayed-loader'
                delayed.write_text(f'#!/bin/sh\necho pending\nsleep 2.4\nexec "{fake}"\n'); delayed.chmod(0o755)
                script = f'PROJECT_ROOT="{directory}"\n' + lease + '\n' + alive
                script += f'SKYNET_BIN="{delayed}"\nCONFIG_FILE=unused\n' + foreground
                with (root / '.world-maintenance.lock').open('a') as lock:
                    child = subprocess.Popen(['sh', '-c', script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    try:
                        self.assertEqual(child.stdout.readline().strip(), 'pending')
                        time.sleep(2.1)
                        with self.assertRaises(BlockingIOError):
                            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        self.assertEqual(child.stdout.readline().strip(), 'launched')
                        acquired = False
                        for _ in range(40):
                            try:
                                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                                acquired = True; break
                            except BlockingIOError:
                                time.sleep(.01)
                        self.assertTrue(acquired, 'confirmed exec must release the startup lease')
                        self.assertIsNone(child.poll())
                        fcntl.flock(lock, fcntl.LOCK_UN)
                        self.assertEqual(child.wait(timeout=2), 0)
                    finally:
                        if child.poll() is None:
                            child.terminate(); child.wait(timeout=2)
                        child.stdout.close(); child.stderr.close()

    def _package(self, directory, new=False, mutate=None):
        directory.mkdir()
        campaign = 'return {width=50,height=50,cities={{x=10,y=20,level=1,art="town",name="Test",footprintRadius=1}},gates={}}'
        if new:
            campaign = campaign.replace('footprintRadius=1', 'footprintRadius=1,attackEntrances={{x=7,y=20},{x=13,y=20}}')
        if mutate == 'campaign':
            campaign = campaign.replace('x=10,y=20', 'x=11,y=20')
        data = {'mapRes_0.lua': 'return {w=50,h=50,list={}}',
                'terrain.lua': 'return {width=50,height=50,blockedCells={}}', 'campaign-map.lua': campaign}
        if mutate == 'terrain':
            data['terrain.lua'] = 'return {width=50,height=50,blockedCells={1}}'
        if mutate == 'resources':
            data['mapRes_0.lua'] = 'return {w=50,h=50,list={[1]={0,0}}}'
        hashes = {}
        for name, content in data.items():
            (directory / name).write_text(content)
            hashes[name] = hashlib.sha256(content.encode()).hexdigest()
        files = ','.join(f'["{name}"]="{digest}"' for name, digest in hashes.items())
        (directory / 'manifest.lua').write_text('return {schemaVersion=2,width=50,height=50,mapRevision="'
            + (NEW if new else OLD) + '",files={' + files + '}}')

    def test_real_lua_verifier_allows_only_entry_additions(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); old = root / 'old'
            self._package(old)
            for label in ['allowed', 'campaign', 'terrain', 'resources']:
                new = root / label; self._package(new, True, None if label == 'allowed' else label)
                result = subprocess.run([str(M.ROOT / 'skynet/3rd/lua/lua'), str(HERE / 'verify_entrance_migration.lua'),
                                         str(M.ROOT), str(old), str(new)], capture_output=True, text=True)
                if label == 'allowed':
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(result.stdout)['entrances'], 2)
                else:
                    self.assertNotEqual(result.returncode, 0, label + ' change must be rejected')


if __name__ == '__main__':
    unittest.main()
