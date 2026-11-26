#!/bin/sh

# 安全关服：经 mcs 按顺序关服务，等所有数据落盘后进程自己退出
#   sh shell/stop.sh [all|game|center]
#     all（默认）: 先关 game（落盘并注销租约），再关 center
#     game       : 只关游戏服
#     center     : 只关中心节点
# 不要直接 kill，没写完的数据会丢

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROJECT_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
WAIT_SEC=${WAIT_SEC:-60}

TARGET=${1:-all}
if [ $# -gt 1 ]; then
	echo "用法: sh shell/stop.sh [all|game|center]" >&2
	exit 1
fi
case "$TARGET" in
	all|game|center) ;;
	-h|--help)
		echo "用法: sh shell/stop.sh [all|game|center]"
		exit 0
		;;
	*)
		echo "错误: 未知目标 $TARGET" >&2
		echo "用法: sh shell/stop.sh [all|game|center]" >&2
		exit 1
		;;
esac

is_alive() {
	st=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
	case "$st" in
		*Z*) return 1 ;;
	esac
	return 0
}

stop_node() {
	NODE_LABEL="$1"
	SKYNET_CFG="$2"
	HOST_CFG="$3"
	DEFAULT_PORT="$4"

	HTTP_PORT=$(tr -d '\r' < "$HOST_CFG" | sed -n 's/^[[:space:]]*http_port[[:space:]]*=[[:space:]]*"\{0,1\}\([^"[:space:]]*\).*/\1/p' | head -n 1)
	HTTP_PORT=${HTTP_PORT:-$DEFAULT_PORT}

	PID_LIST=$(
		for p in $(pgrep -f "skynet $SKYNET_CFG"); do
			if is_alive "$p"; then
				echo "$p"
			fi
		done
	)
	if [ -z "$PID_LIST" ]; then
		echo "${NODE_LABEL}没在运行"
		return 0
	fi
	if [ "$(echo "$PID_LIST" | wc -l)" -gt 1 ]; then
		echo "错误: 有多个${NODE_LABEL}进程在跑: $(echo $PID_LIST)，请先手动确认" >&2
		return 1
	fi
	PID=$PID_LIST

	echo "正在关闭${NODE_LABEL} (pid=$PID, http_port=$HTTP_PORT)..."
	OUT=$(curl -sS --max-time 120 -w "\n%{http_code}" "http://127.0.0.1:$HTTP_PORT/?method_tag=1" 2>&1)
	CURL_RET=$?
	HTTP_CODE=$(echo "$OUT" | tail -n 1)
	RESULT=$(echo "$OUT" | sed '$d')
	if [ "$CURL_RET" -ne 0 ]; then
		echo "错误: 请求 127.0.0.1:$HTTP_PORT 失败 (curl=$CURL_RET)：$RESULT" >&2
		echo "7=端口没监听（还没起完/端口配置不一致），52=连接被关（来源 IP 不在 mcs 白名单），28=超时（看日志卡在哪一步）" >&2
		return 1
	fi
	echo "mcs: $RESULT"
	case "$HTTP_CODE:$RESULT" in
		200:stopped*) ;;
		*)
			echo "错误: 关服没有执行 (http=$HTTP_CODE)，进程仍在运行" >&2
			return 1
			;;
	esac

	i=0
	while is_alive "$PID"; do
		if [ "$i" -ge "$WAIT_SEC" ]; then
			echo "错误: ${WAIT_SEC} 秒后进程仍在，请看日志确认是否卡在某个服务" >&2
			return 1
		fi
		sleep 1
		i=$((i + 1))
	done
	echo "${NODE_LABEL}已关服"
}

if [ "$TARGET" = "all" ] || [ "$TARGET" = "game" ]; then
	stop_node "游戏服" "../config/main_node" "$PROJECT_ROOT/config/main_node" 33023 || exit 1
fi

if [ "$TARGET" = "all" ] || [ "$TARGET" = "center" ]; then
	stop_node "中心节点" "../config/center_node" "$PROJECT_ROOT/config/center_node" 33024 || exit 1
fi
