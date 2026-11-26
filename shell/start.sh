#!/bin/sh

# Skynet 服务器启动脚本
#   sh shell/start.sh [all|game|center] [-f] [--no-tail]
#     all（默认）: 先后台拉起 center，再启动 game
#     game       : 只启动游戏服
#     center     : 只启动中心节点
#     -f         : 前台运行（调试用，ctrl+c 直接杀进程，未落盘数据会丢）
#     --no-tail  : 后台就绪后直接返回，不持续 tail 日志
# 关服用 sh shell/stop.sh [all|game|center]

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROJECT_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

TARGET=""
FOREGROUND=0
NO_TAIL=0
for arg in "$@"; do
	case "$arg" in
		all|game|center)
			if [ -n "$TARGET" ]; then
				echo "错误: 只能指定一个目标 (all|game|center)" >&2
				exit 1
			fi
			TARGET="$arg"
			;;
		-f) FOREGROUND=1 ;;
		--no-tail) NO_TAIL=1 ;;
		-h|--help)
			echo "用法: sh shell/start.sh [all|game|center] [-f] [--no-tail]"
			exit 0
			;;
		*)
			echo "错误: 未知参数 $arg" >&2
			echo "用法: sh shell/start.sh [all|game|center] [-f] [--no-tail]" >&2
			exit 1
			;;
	esac
done
TARGET=${TARGET:-all}

cd "$PROJECT_ROOT" || {
	echo "错误: 无法切换到项目根目录 $PROJECT_ROOT" >&2
	exit 1
}

LOG_DIR="$PROJECT_ROOT/log"
DEBUG_LOG="$LOG_DIR/debug/common_$(date +%Y%m%d).log"
mkdir -p "$LOG_DIR/debug"
touch "$DEBUG_LOG"
START_LINE=$(($(wc -l < "$DEBUG_LOG") + 1))

# 僵尸进程（父进程是看日志的 tail）不算还在跑
is_alive() {
	st=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
	case "$st" in
		*Z*) return 1 ;;
	esac
	return 0
}

# all 模式：先确保 center 已运行，再继续启动 game
if [ "$TARGET" = "all" ]; then
	CENTER_PID=""
	for p in $(pgrep -f "skynet ../config/center_node"); do
		if is_alive "$p"; then
			CENTER_PID="$CENTER_PID $p"
		fi
	done
	if [ -n "$CENTER_PID" ]; then
		echo "中心节点已在运行 (pid=$(echo $CENTER_PID))，跳过启动"
	else
		sh "$SCRIPT_DIR/start.sh" center --no-tail || exit 1
	fi
fi

if [ "$TARGET" = "center" ]; then
	CONFIG_FILE="../config/center_node"
	HOST_CONFIG="$PROJECT_ROOT/config/center_node"
	LOG_FILE="$LOG_DIR/skynet_center.log"
	DEFAULT_HTTP_PORT=33024
	NODE_LABEL="中心节点"
	STOP_HINT="sh shell/stop.sh center"
else
	CONFIG_FILE="../config/main_node"
	HOST_CONFIG="$PROJECT_ROOT/config/main_node"
	LOG_FILE="$LOG_DIR/skynet.log"
	DEFAULT_HTTP_PORT=33023
	NODE_LABEL="游戏服"
	STOP_HINT="sh shell/stop.sh"
fi

# SLG_WORLD_MAINTENANCE_LOCK：只锁启动阶段；离线地图迁移持排他锁。
exec 9>"$PROJECT_ROOT/.world-maintenance.lock" || exit 1
flock -s -n 9 || { echo "错误: 地图维护进行中，暂不能启动" >&2; exit 1; }

SKYNET_DIR="$PROJECT_ROOT/skynet"
SKYNET_BIN="$SKYNET_DIR/skynet"

if [ ! -d "$SKYNET_DIR" ]; then
	echo "错误: 找不到 skynet 目录: $SKYNET_DIR" >&2
	exit 1
fi

if [ ! -f "$SKYNET_BIN" ]; then
	echo "错误: 找不到 skynet 可执行文件: $SKYNET_BIN" >&2
	exit 1
fi

if [ ! -x "$SKYNET_BIN" ]; then
	echo "错误: skynet 文件没有执行权限: $SKYNET_BIN" >&2
	exit 1
fi

if [ ! -f "$SKYNET_DIR/$CONFIG_FILE" ]; then
	echo "错误: 找不到配置文件: $SKYNET_DIR/$CONFIG_FILE" >&2
	exit 1
fi

echo "正在启动${NODE_LABEL}..."
echo "配置文件: $CONFIG_FILE"
echo "工作目录: $SKYNET_DIR"
echo "----------------------------------------"

OLD_PID=""
for p in $(pgrep -f "skynet $CONFIG_FILE"); do
	if is_alive "$p"; then
		OLD_PID="$OLD_PID $p"
	fi
done
if [ -n "$OLD_PID" ]; then
	echo "错误: ${NODE_LABEL}已在运行 (pid=$(echo $OLD_PID))，先 $STOP_HINT" >&2
	exit 1
fi

cd "$SKYNET_DIR" || {
	echo "错误: 无法切换到 Skynet 目录 $SKYNET_DIR" >&2
	exit 1
}

if [ "$FOREGROUND" = "1" ]; then
	# 子进程不继承启动锁，确认 exec 完成后释放，不覆盖正常服务生命周期。
	"$SKYNET_BIN" "$CONFIG_FILE" 9>&- &
	FOREGROUND_PID=$!
	trap 'kill -TERM "$FOREGROUND_PID" 2>/dev/null' INT TERM
	# 启动被调度延迟或暂停时仍持锁；不能因超时放行维护后再启动。
	while is_alive "$FOREGROUND_PID" && [ "$(cat /proc/$FOREGROUND_PID/comm 2>/dev/null)" != "skynet" ]; do
		sleep 0.02
	done
	exec 9>&-
	wait "$FOREGROUND_PID"
	exit $?
fi

touch "$LOG_FILE"
# setsid --fork 把 skynet 交给 init，避免关服后变成 tail 的僵尸子进程
PID_FIFO=$(mktemp -u)
mkfifo "$PID_FIFO"
setsid --fork sh -c "exec 9>&-; echo \$\$ > '$PID_FIFO'; exec '$SKYNET_BIN' '$CONFIG_FILE' >> '$LOG_FILE' 2>&1 < /dev/null"
read PID < "$PID_FIFO"
rm -f "$PID_FIFO"
# FIFO 在 exec 前返回 PID，必须确认已成为游戏进程再进入就绪等待。
while is_alive "$PID" && [ "$(cat /proc/$PID/comm 2>/dev/null)" != "skynet" ]; do
	sleep 0.02
done
echo "后台启动${NODE_LABEL} pid=$PID，Ctrl+C 只停止看日志。关服: $STOP_HINT"
echo "调试日志: $DEBUG_LOG"

read_cfg() {
	tr -d '\r' < "$HOST_CONFIG" | sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"[:space:]]*\).*/\1/p" | head -n 1
}
HTTP_PORT=$(read_cfg http_port)
HTTP_PORT=${HTTP_PORT:-$DEFAULT_HTTP_PORT}
WAIT_SEC=${WAIT_SEC:-90}
i=0
while [ "$i" -lt "$WAIT_SEC" ]; do
	if ! kill -0 "$PID" 2>/dev/null; then
		echo "错误: ${NODE_LABEL}进程已退出，看 $LOG_FILE" >&2
		exit 1
	fi
	STATUS=$(curl -sS --max-time 1 "http://127.0.0.1:$HTTP_PORT/?method_tag=3" 2>/dev/null || true)
	if [ "$STATUS" = "ready" ]; then
		break
	fi
	i=$((i + 1))
	sleep 1
done
if [ "$STATUS" != "ready" ]; then
	echo "错误: ${NODE_LABEL} ${WAIT_SEC}s 内没有就绪，看 $LOG_FILE" >&2
	exit 1
fi
exec 9>&-

# debug 大约每秒落盘，等一次再截断，避免启动日志落到标志后面
sleep 1
END_LINE=$(wc -l < "$DEBUG_LOG")
if [ "$END_LINE" -ge "$START_LINE" ]; then
	tail -n +"$START_LINE" "$DEBUG_LOG" | head -n $((END_LINE - START_LINE + 1))
fi

if [ "$TARGET" = "center" ]; then
	echo "center ready"
else
	echo "***       *******   *******   *******   *******     ***     ***       ***     ***   ***    ********"
	echo "***         ***       ***     ***       ***   **    ***     ***      *****    ***   ***    ***     "
	echo "***         ***       ***     *******   ***    **   ***     ***     *** ***   ***   ***    ******  "
	echo "***         ***       ***     ***       *******     ***  *  ***    *********  ***   ***    ***     "
	echo "***         ***       ***     ***       ***   **    *** *** ***   ***     ***  ***  ***    ***     "
	echo "*******   *******     ***     *******   ***    **    ***   ***   ****     ****   ***       ********"
fi

if [ "$NO_TAIL" = "1" ]; then
	exit 0
fi
exec tail -n +$((END_LINE + 1)) -F "$DEBUG_LOG"
