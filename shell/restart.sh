#!/bin/sh

# 安全关服后重新启动。随后和 start.sh 一样 tail 当天的 log/debug 日志；-f 则前台运行
#   sh shell/restart.sh [all|game|center] [-f] [--no-tail]

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

TARGET=""
START_FLAGS=""
for arg in "$@"; do
	case "$arg" in
		all|game|center)
			if [ -n "$TARGET" ]; then
				echo "错误: 只能指定一个目标 (all|game|center)" >&2
				exit 1
			fi
			TARGET="$arg"
			;;
		-f|--no-tail)
			START_FLAGS="$START_FLAGS $arg"
			;;
		-h|--help)
			echo "用法: sh shell/restart.sh [all|game|center] [-f] [--no-tail]"
			exit 0
			;;
		*)
			echo "错误: 未知参数 $arg" >&2
			echo "用法: sh shell/restart.sh [all|game|center] [-f] [--no-tail]" >&2
			exit 1
			;;
	esac
done
TARGET=${TARGET:-all}

sh "$SCRIPT_DIR/stop.sh" "$TARGET" || exit 1
# shellcheck disable=SC2086
exec sh "$SCRIPT_DIR/start.sh" "$TARGET" $START_FLAGS
