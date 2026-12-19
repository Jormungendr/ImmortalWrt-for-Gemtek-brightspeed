#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
INIT_SCRIPT="$ROOT/target/linux/airoha/an7581/base-files/etc/init.d/airoha-irq-affinity"
STEER_SCRIPT="$ROOT/package/network/config/airoha-an7581-mt7996-board/files/usr/libexec/platform/packet-steering.sh"

sh -n "$INIT_SCRIPT"
sh -n "$STEER_SCRIPT"

grep -Eq '^START=99$' "$INIT_SCRIPT"
grep -Eq '^USE_PROCD=1$' "$INIT_SCRIPT"
! grep -Eq '^[[:space:]]*boot[[:space:]]*\(\)' "$INIT_SCRIPT"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/airoha-irq-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin" "$WORK/lib/functions" "$WORK/proc/irq" \
	"$WORK/sys/devices/system/cpu" "$WORK/sys/class/net"

cat > "$WORK/lib/functions.sh" <<EOF
board_name() {
	cat "$WORK/board_name"
}
EOF
: > "$WORK/lib/functions/system.sh"

cat > "$WORK/bin/taskset" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-pc" ]; then
	printf '%s %s\n' "$2" "$3" >> "$MOCK_TASKSET_LOG"
elif [ "${1:-}" = "-p" ]; then
	printf 'mask:%s %s\n' "$2" "$3" >> "$MOCK_TASKSET_LOG"
fi
exit 0
EOF
chmod +x "$WORK/bin/taskset"

cat > "$WORK/bin/uci" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_PACKET_STEERING:-}" ] && [ "${3:-}" = "network.@globals[0].packet_steering" ]; then
	printf '%s\n' "$MOCK_PACKET_STEERING"
fi
exit 0
EOF
chmod +x "$WORK/bin/uci"

cat > "$WORK/bin/packet-steering.uc" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/uc.log"
for rps in "$WORK"/sys/class/net/*/queues/rx-*/rps_cpus; do
	[ -e "\$rps" ] && printf 'f\n' > "\$rps"
done
exit 0
EOF
chmod +x "$WORK/bin/packet-steering.uc"

cat > "$WORK/mock-rc-common" <<'EOF'
#!/bin/sh
initscript="$1"
action="${2:-start}"
shift 2 || true
procd_open_instance() { :; }
procd_close_instance() { :; }
procd_add_reload_trigger() {
	printf 'reload_trigger %s\n' "$*" >> "$MOCK_PROCD_LOG"
}
procd_add_raw_trigger() {
	printf 'raw_trigger %s\n' "$*" >> "$MOCK_PROCD_LOG"
}
. "$initscript"
case "$action" in
	start) start_service ;;
	reload) reload_service ;;
	stop) stop_service ;;
	triggers) service_triggers ;;
	*) echo "unknown action: $action" >&2; exit 2 ;;
esac
EOF
chmod +x "$WORK/mock-rc-common"

rewrite_script() {
	src="$1"
	dst="$2"
	sed \
		-e "s|/proc/interrupts|$WORK/proc/interrupts|g" \
		-e "s|/proc/irq|$WORK/proc/irq|g" \
		-e "s|/proc/|$WORK/proc/|g" \
		-e "s|\"/proc\"|\"$WORK/proc\"|g" \
		-e "s|:-/proc}|:-$WORK/proc}|g" \
		-e "s|/sys/devices/system/cpu|$WORK/sys/devices/system/cpu|g" \
		-e "s|/sys/class/net|$WORK/sys/class/net|g" \
		-e "s|/lib/functions/system.sh|$WORK/lib/functions/system.sh|g" \
		-e "s|/lib/functions.sh|$WORK/lib/functions.sh|g" \
		-e "s|/usr/libexec/network/packet-steering.uc|$WORK/bin/packet-steering.uc|g" \
		-e "s|/usr/libexec/platform/packet-steering.sh|$WORK/packet-steering.sh|g" \
		-e "s|/etc/init.d/airoha-irq-affinity|$WORK/airoha-irq-affinity|g" \
		"$src" > "$dst"
	chmod +x "$dst"
}

rewrite_script "$INIT_SCRIPT" "$WORK/airoha-irq-affinity"
rewrite_script "$STEER_SCRIPT" "$WORK/packet-steering.sh"

export PATH="$WORK/bin:$PATH"
export MOCK_TASKSET_LOG="$WORK/taskset.log"
export MOCK_PROCD_LOG="$WORK/procd.log"
export PROC_ROOT="$WORK/proc"
export PROC_INTERRUPTS="$WORK/proc/interrupts"
export PROC_IRQ_DIR="$WORK/proc/irq"
export SYSFS_CPU_DIR="$WORK/sys/devices/system/cpu"
export SYSFS_NET_DIR="$WORK/sys/class/net"
export PACKET_STEERING_SCRIPT="$WORK/packet-steering.sh"

setup_cpus() {
	count="$1"
	rm -rf "$WORK/sys/devices/system/cpu"/cpu*
	i=0
	while [ "$i" -lt 4 ]; do
		mkdir -p "$WORK/sys/devices/system/cpu/cpu$i"
		if [ "$i" -lt "$count" ]; then
			printf '1\n' > "$WORK/sys/devices/system/cpu/cpu$i/online"
		else
			printf '0\n' > "$WORK/sys/devices/system/cpu/cpu$i/online"
		fi
		i=$((i + 1))
	done
}

reset_irqs() {
	rm -rf "$WORK/proc/irq"/*
	for irq in "$@"; do
		mkdir -p "$WORK/proc/irq/$irq"
		printf 'f\n' > "$WORK/proc/irq/$irq/smp_affinity"
	done
}

reset_netdevs() {
	rm -rf "$WORK/sys/class/net"/*
	for dev in "$@"; do
		mkdir -p "$WORK/sys/class/net/$dev/queues/rx-0"
		printf '0\n' > "$WORK/sys/class/net/$dev/queues/rx-0/rps_cpus"
	done
}

reset_tasks() {
	rm -rf "$WORK/proc"/[0-9]*
	: > "$MOCK_TASKSET_LOG"
	: > "$WORK/uc.log"
}

add_task() {
	pid="$1"
	tid="$2"
	comm="$3"
	mkdir -p "$WORK/proc/$pid/task/$tid"
	printf '%s\n' "$comm" > "$WORK/proc/$pid/task/$tid/comm"
}

read_val() {
	tr -d ' \n\r' < "$1"
}

# 1. Verify procd triggers on airoha-irq-affinity
: > "$MOCK_PROCD_LOG"
"$WORK/mock-rc-common" "$WORK/airoha-irq-affinity" triggers
grep -qx 'reload_trigger network' "$MOCK_PROCD_LOG"
grep -Eq '^raw_trigger interface\.\* 2000 .*airoha-irq-affinity reload$' "$MOCK_PROCD_LOG"

# 2. XG2010G (gemtek,xg2010g-ubi): IRQ + RPS affinity
printf 'gemtek,xg2010g-ubi\n' > "$WORK/board_name"
setup_cpus 4
cat > "$WORK/proc/interrupts" <<'EOF'
           CPU0       CPU1       CPU2       CPU3
 11:       1234       2345       3456       4567     GICv3  30 Level     arch_timer
 42:        500          0          0          0     GICv3  74 Level     qdma0
 43:        200          0          0          0     GICv3  75 Level     qdma1
 44:        100          0          0          0     GICv3  76 Level     airoha-xpon
 45:         50          0          0          0     GICv3  77 Level     airoha-xpon-phy
EOF

for action in start reload; do
	reset_irqs 11 42 43 44 45
	reset_netdevs lan1 lan2 lan3 pon0 wan
	"$WORK/mock-rc-common" "$WORK/airoha-irq-affinity" "$action"
	[ "$(read_val "$WORK/proc/irq/11/smp_affinity")" = "f" ]
	[ "$(read_val "$WORK/proc/irq/42/smp_affinity")" = "1" ]
	[ "$(read_val "$WORK/proc/irq/43/smp_affinity")" = "2" ]
	[ "$(read_val "$WORK/proc/irq/44/smp_affinity")" = "2" ]
	[ "$(read_val "$WORK/proc/irq/45/smp_affinity")" = "2" ]
	[ "$(read_val "$WORK/sys/class/net/lan1/queues/rx-0/rps_cpus")" = "4" ]
	[ "$(read_val "$WORK/sys/class/net/lan2/queues/rx-0/rps_cpus")" = "4" ]
	[ "$(read_val "$WORK/sys/class/net/lan3/queues/rx-0/rps_cpus")" = "4" ]
	[ "$(read_val "$WORK/sys/class/net/pon0/queues/rx-0/rps_cpus")" = "8" ]
	[ "$(read_val "$WORK/sys/class/net/wan/queues/rx-0/rps_cpus")" = "8" ]
done

# XG2010G via packet-steering.sh directly
reset_irqs 11 42 43 44 45
reset_netdevs lan1 pon0 wan
reset_tasks
sh "$WORK/packet-steering.sh" 1
[ "$(read_val "$WORK/proc/irq/11/smp_affinity")" = "f" ]
[ "$(read_val "$WORK/proc/irq/42/smp_affinity")" = "1" ]
[ "$(read_val "$WORK/proc/irq/43/smp_affinity")" = "2" ]
[ "$(read_val "$WORK/proc/irq/44/smp_affinity")" = "2" ]
[ "$(read_val "$WORK/proc/irq/45/smp_affinity")" = "2" ]
[ "$(read_val "$WORK/sys/class/net/lan1/queues/rx-0/rps_cpus")" = "4" ]
[ "$(read_val "$WORK/sys/class/net/pon0/queues/rx-0/rps_cpus")" = "8" ]
[ "$(read_val "$WORK/sys/class/net/wan/queues/rx-0/rps_cpus")" = "8" ]

# 3. XR1710G / XR1710G-AP (gemtek,xr1710g & gemtek,xr1710g-ubi): IRQ, NAPI, TX, RPS
cat > "$WORK/proc/interrupts" <<'EOF'
           CPU0       CPU1       CPU2       CPU3
 11:       1234       2345       3456       4567     GICv3  30 Level     arch_timer
 42:        500          0          0          0     GICv3  74 Level     airoha_eth.0
 43:        200          0          0          0     GICv3  75 Level     qdma0
 44:        100          0          0          0     GICv3  76 Level     qdma1
 45:         50          0          0          0     GICv3  80 Level     mt76-npu.0
 46:         50          0          0          0     GICv3  81 Level     mt76-npu.1
EOF

for board in gemtek,xr1710g gemtek,xr1710g-ubi; do
	printf '%s\n' "$board" > "$WORK/board_name"
	setup_cpus 4
	reset_irqs 11 42 43 44 45 46
	reset_netdevs lan1 lan2 wan
	reset_tasks
	add_task 101 101 'napi/phy0-1'
	add_task 102 102 'napi/phy0-2'
	add_task 103 103 'napi/phy0-BAND2'
	add_task 104 104 'napi/phy0-BAND1'
	add_task 105 105 'mt76-tx phy0'
	add_task 106 106 'kworker/0:1'

	"$WORK/mock-rc-common" "$WORK/airoha-irq-affinity" start
	[ "$(read_val "$WORK/proc/irq/11/smp_affinity")" = "f" ]
	[ "$(read_val "$WORK/proc/irq/42/smp_affinity")" = "1" ]
	[ "$(read_val "$WORK/proc/irq/43/smp_affinity")" = "1" ]
	[ "$(read_val "$WORK/proc/irq/44/smp_affinity")" = "1" ]
	[ "$(read_val "$WORK/proc/irq/45/smp_affinity")" = "4" ]
	[ "$(read_val "$WORK/proc/irq/46/smp_affinity")" = "2" ]

	reset_irqs 11 42 43 44 45 46
	reset_netdevs lan1 lan2 wan
	reset_tasks
	add_task 101 101 'napi/phy0-1'
	add_task 102 102 'napi/phy0-2'
	add_task 103 103 'napi/phy0-BAND2'
	add_task 104 104 'napi/phy0-BAND1'
	add_task 105 105 'mt76-tx phy0'
	add_task 106 106 'kworker/0:1'

	sh "$WORK/packet-steering.sh" 1
	grep -qx '1' "$WORK/uc.log"
	[ "$(read_val "$WORK/proc/irq/11/smp_affinity")" = "f" ]
	[ "$(read_val "$WORK/proc/irq/42/smp_affinity")" = "1" ]
	[ "$(read_val "$WORK/proc/irq/43/smp_affinity")" = "1" ]
	[ "$(read_val "$WORK/proc/irq/44/smp_affinity")" = "1" ]
	[ "$(read_val "$WORK/proc/irq/45/smp_affinity")" = "4" ]
	[ "$(read_val "$WORK/proc/irq/46/smp_affinity")" = "2" ]

	grep -qx '1 103' "$MOCK_TASKSET_LOG"
	grep -qx '2 104' "$MOCK_TASKSET_LOG"
	grep -qx '3 105' "$MOCK_TASKSET_LOG"
	! grep -q ' 106$' "$MOCK_TASKSET_LOG"

	cpu_101="$(awk '$2 == 101 { c = $1 } END { print c }' "$MOCK_TASKSET_LOG")"
	cpu_102="$(awk '$2 == 102 { c = $1 } END { print c }' "$MOCK_TASKSET_LOG")"
	case "$cpu_101:$cpu_102" in
		1:2|2:1) ;;
		*)
			echo "expected napi/phy0-{1,2} distributed across CPU1 and CPU2, got $cpu_101:$cpu_102" >&2
			exit 1
			;;
	esac

	for dev in lan1 lan2 wan; do
		rps="$(read_val "$WORK/sys/class/net/$dev/queues/rx-0/rps_cpus")"
		[ "$rps" = "8" ] || [ "$rps" = "0" ]
	done
done

# 4. Mode 0 exits cleanly without touching IRQ/NAPI affinity
reset_irqs 42 45 46
reset_tasks
add_task 105 105 'mt76-tx phy0'
sh "$WORK/packet-steering.sh" 0
grep -qx '0' "$WORK/uc.log"
[ "$(read_val "$WORK/proc/irq/42/smp_affinity")" = "f" ]
[ ! -s "$MOCK_TASKSET_LOG" ]

# 4b. Regression: packet_steering=0 on gemtek,xr1710g-ubi exits 0 on reload,
# still pins airoha_eth IRQ to CPU0, and does NOT invoke packet-steering.sh.
printf 'gemtek,xr1710g-ubi\n' > "$WORK/board_name"
setup_cpus 4
reset_irqs 11 42 45 46
reset_netdevs lan1 wan
reset_tasks
add_task 101 101 'napi/phy0-1'
add_task 105 105 'mt76-tx phy0'
MOCK_PACKET_STEERING=0 "$WORK/mock-rc-common" "$WORK/airoha-irq-affinity" reload
[ "$(read_val "$WORK/proc/irq/11/smp_affinity")" = "f" ]
[ "$(read_val "$WORK/proc/irq/42/smp_affinity")" = "1" ]
[ ! -s "$WORK/uc.log" ]
[ ! -s "$MOCK_TASKSET_LOG" ]
[ "$(read_val "$WORK/sys/class/net/lan1/queues/rx-0/rps_cpus")" = "0" ]

# 5. Degraded 2-CPU online mask does not pin to offline CPUs 2 or 3
printf 'gemtek,xr1710g\n' > "$WORK/board_name"
setup_cpus 2
reset_irqs 42 45 46
reset_netdevs lan1 wan
reset_tasks
add_task 101 101 'napi/phy0-1'
add_task 105 105 'mt76-tx phy0'
"$WORK/mock-rc-common" "$WORK/airoha-irq-affinity" start
sh "$WORK/packet-steering.sh" 1
! grep -Eq '^[23] ' "$MOCK_TASKSET_LOG"

# 6. Non-target AN7581 board exits 0 without modifying affinity
printf 'nokia,xg-040g-md-ubi\n' > "$WORK/board_name"
setup_cpus 4
reset_irqs 42 43 44 45 46
reset_netdevs lan1 wan
reset_tasks
add_task 105 105 'mt76-tx phy0'
"$WORK/mock-rc-common" "$WORK/airoha-irq-affinity" start
sh "$WORK/packet-steering.sh" 1
[ "$(read_val "$WORK/proc/irq/42/smp_affinity")" = "f" ]
[ "$(read_val "$WORK/proc/irq/45/smp_affinity")" = "f" ]
[ "$(read_val "$WORK/sys/class/net/lan1/queues/rx-0/rps_cpus")" = "f" ]
[ ! -s "$MOCK_TASKSET_LOG" ]

echo 'Airoha IRQ, NAPI, and RPS affinity unit tests passed'
