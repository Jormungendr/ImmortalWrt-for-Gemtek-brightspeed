#!/bin/sh

if ! command -v board_name >/dev/null 2>&1; then
	[ -r "${IPKG_INSTROOT}/lib/functions.sh" ] && . "${IPKG_INSTROOT}/lib/functions.sh"
	[ -r "${IPKG_INSTROOT}/lib/functions/system.sh" ] && . "${IPKG_INSTROOT}/lib/functions/system.sh"
fi

if ! command -v board_name >/dev/null 2>&1; then
	board_name() {
		[ -e /tmp/sysinfo/board_name ] && cat /tmp/sysinfo/board_name || echo "generic"
	}
fi

mode="$1"

steering_flows=""
if command -v uci >/dev/null 2>&1; then
	steering_flows="$(uci -q get 'network.@globals[0].steering_flows' 2>/dev/null)"
fi
opts=""
case "$steering_flows" in
	''|*[!0-9]*) ;;
	*) [ "$steering_flows" -gt 0 ] && opts="-l $steering_flows" ;;
esac

if [ -x /usr/libexec/network/packet-steering.uc ]; then
	/usr/libexec/network/packet-steering.uc $opts "$mode"
fi

[ "$mode" != "0" ] || exit 0

board="$(board_name)"
case "$board" in
	gemtek,xr1710g|gemtek,xr1710g-ubi) ;;
	gemtek,xg2010g|gemtek,xg2010g-ubi|gemtek,xg2010g-2g|gemtek,xg2010g-2g-ubi) ;;
	gemtek,w1700k-ubi|*) exit 0 ;;
esac

PROC_ROOT="${PROC_ROOT:-/proc}"
PROC_INTERRUPTS="${PROC_INTERRUPTS:-/proc/interrupts}"
PROC_IRQ_DIR="${PROC_IRQ_DIR:-/proc/irq}"
SYSFS_CPU_DIR="${SYSFS_CPU_DIR:-/sys/devices/system/cpu}"
SYSFS_NET_DIR="${SYSFS_NET_DIR:-/sys/class/net}"

ONLINE_CPUS=""
cpu_count=0
for cpu_path in "$SYSFS_CPU_DIR"/cpu[0-9]*; do
	[ -d "$cpu_path" ] || continue
	cpu_id="${cpu_path##*/cpu}"
	case "$cpu_id" in
		''|*[!0-9]*) continue ;;
	esac
	if [ -r "$cpu_path/online" ]; then
		[ "$(cat "$cpu_path/online" 2>/dev/null)" = "0" ] && continue
	fi
	ONLINE_CPUS="${ONLINE_CPUS}${ONLINE_CPUS:+ }${cpu_id}"
	cpu_count=$((cpu_count + 1))
done

# Keep CPU0 available for the GIC and Ethernet hard IRQs when multiple CPUs are online.
[ "$cpu_count" -gt 1 ] || exit 0

cpu_is_online() {
	case " $ONLINE_CPUS " in
		*" $1 "*) return 0 ;;
		*) return 1 ;;
	esac
}

resolve_cpu() {
	local target="$1"
	local idx=0
	local pick cid

	if cpu_is_online "$target"; then
		echo "$target"
		return 0
	fi

	pick=$((target % cpu_count))
	for cid in $ONLINE_CPUS; do
		if [ "$idx" -eq "$pick" ]; then
			echo "$cid"
			return 0
		fi
		idx=$((idx + 1))
	done

	return 1
}

cpu_mask() {
	printf '%x' $((1 << $1))
}

set_irq_affinity() {
	local irq="$1"
	local target_cpu="$2"
	local affinity_file="$PROC_IRQ_DIR/$irq/smp_affinity"
	local cpu mask

	[ -e "$affinity_file" ] || return 0
	cpu="$(resolve_cpu "$target_cpu")" || return 0
	mask="$(cpu_mask "$cpu")"
	{ printf '%s\n' "$mask" > "$affinity_file"; } >/dev/null 2>&1 || true
}

set_rps_cpus() {
	local netdev_glob="$1"
	local target_cpu="$2"
	local cpu mask q

	cpu="$(resolve_cpu "$target_cpu")" || return 0
	mask="$(cpu_mask "$cpu")"

	for q in "$SYSFS_NET_DIR"/$netdev_glob/queues/rx-*/rps_cpus; do
		[ -e "$q" ] || continue
		{ printf '%s\n' "$mask" > "$q"; } >/dev/null 2>&1 || true
	done
}

pin_tid() {
	local tid="$1"
	local target_cpu="$2"
	local cpu

	cpu="$(resolve_cpu "$target_cpu")" || return 0
	{ taskset -pc "$cpu" "$tid"; } >/dev/null 2>&1 || true
}

bind_irqs() {
	local line irq_num irq_desc

	[ -r "$PROC_INTERRUPTS" ] || return 0

	while IFS= read -r line; do
		case "$line" in
			*:*) ;;
			*) continue ;;
		esac

		irq_num="${line%%:*}"
		irq_num="${irq_num#"${irq_num%%[! 	]*}"}"
		irq_num="${irq_num%"${irq_num##*[! 	]}"}"
		case "$irq_num" in
			''|*[!0-9]*) continue ;;
		esac

		irq_desc="${line#*:}"

		case "$board" in
			gemtek,xr1710g|gemtek,xr1710g-ubi)
				case "$irq_desc" in
					*airoha_eth*|*qdma0*|*qdma1*)
						set_irq_affinity "$irq_num" 0
						;;
					*mt76-npu.1*|*BAND2*)
						set_irq_affinity "$irq_num" 1
						;;
					*mt76-npu.0*|*BAND1*)
						set_irq_affinity "$irq_num" 2
						;;
				esac
				;;
			gemtek,xg2010g|gemtek,xg2010g-ubi|gemtek,xg2010g-2g|gemtek,xg2010g-2g-ubi)
				case "$irq_desc" in
					*qdma0*)
						set_irq_affinity "$irq_num" 0
						;;
					*qdma1*|*airoha-xpon*)
						set_irq_affinity "$irq_num" 1
						;;
				esac
				;;
		esac
	done < "$PROC_INTERRUPTS"
}

case "$board" in
	gemtek,xr1710g|gemtek,xr1710g-ubi)
		bind_irqs

		next_napi_cpu=1
		seen_tids=" "

		for comm in "$PROC_ROOT"/[0-9]*/task/[0-9]*/comm "$PROC_ROOT"/[0-9]*/comm; do
			[ -r "$comm" ] || continue
			name=""
			read -r name < "$comm" 2>/dev/null || continue
			task="${comm%/comm}"
			tid="${task##*/}"
			case "$tid" in
				''|*[!0-9]*) continue ;;
			esac
			case "$seen_tids" in
				*" $tid "*) continue ;;
			esac
			seen_tids="${seen_tids}${tid} "

			case "$name" in
				*BAND2*)
					pin_tid "$tid" 1
					;;
				*BAND1*)
					pin_tid "$tid" 2
					;;
				napi/phy*)
					pin_tid "$tid" "$next_napi_cpu"
					if [ "$cpu_count" -ge 3 ]; then
						if [ "$next_napi_cpu" -eq 1 ]; then
							next_napi_cpu=2
						else
							next_napi_cpu=1
						fi
					else
						next_napi_cpu=1
					fi
					;;
				mt76-tx*)
					pin_tid "$tid" 3
					;;
			esac
		done

		# Override packet-steering.uc RPS so lan*/wan* softirq stack work stays on CPU3
		# without contending with airoha_eth (CPU0) or 6G/5G NAPI (CPU1/CPU2).
		set_rps_cpus "lan[0-9]*" 3
		set_rps_cpus "wan*" 3
		;;
	gemtek,xg2010g|gemtek,xg2010g-ubi|gemtek,xg2010g-2g|gemtek,xg2010g-2g-ubi)
		bind_irqs
		set_rps_cpus "lan[0-9]*" 2
		set_rps_cpus "pon[0-9]*" 3
		set_rps_cpus "wan*" 3
		;;
esac
