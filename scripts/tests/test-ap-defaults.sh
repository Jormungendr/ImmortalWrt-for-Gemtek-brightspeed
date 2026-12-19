#!/bin/sh
# Run only inside a disposable OpenWrt container:
# docker run --rm --network=none -v "$PWD:/w:ro" \
#   immortalwrt/rootfs:x86-generic-openwrt-24.10 sh /w/scripts/tests/test-ap-defaults.sh
set -eu
mkdir -p /tmp/sysinfo /etc/config /var/lock /usr/share/naoki66-firmware \
	/tmp/ap-phy0 /tmp/mock-debugfs-ieee80211/phy0/mt76
printf 'gemtek,xr1710g\n' > /tmp/sysinfo/board_name
printf 'ap\n' > /usr/share/naoki66-firmware/variant
# Keep service lifecycle checks inside this disposable fixture.
for service in dnsmasq odhcpd firewall miniupnpd; do
	cat > "/etc/init.d/$service" <<'EOF'
#!/bin/sh
printf '%s %s\n' "${0##*/}" "$1" >> /tmp/ap-service-actions
EOF
	chmod +x "/etc/init.d/$service"
done
sh /w/target/linux/airoha/an7581/base-files/etc/uci-defaults/18-xr1710g-firewall-defaults
ACTION=add DEVICE=phy0-ap0 sh /w/package/network/config/airoha-an7581-mt7996-board/files/etc/hotplug.d/net/99-ppe-reload
[ ! -e /tmp/ap-service-actions ]
[ ! -e /var/run/fw_reload.pending ]

sed 's|/sys/class/ieee80211/phy0|/tmp/ap-phy0|g' \
	/w/package/network/config/airoha-an7581-mt7996-board/files/etc/uci-defaults/03_wireless \
	> /tmp/ap-wireless.sh
sed 's|/sys/kernel/debug/ieee80211|/tmp/mock-debugfs-ieee80211|g' \
	/w/package/network/config/airoha-an7581-mt7996-board/files/etc/hotplug.d/ieee80211/30-mt7996-5g6g-tuning \
	> /tmp/ap-tuning.sh
# Docker bind-mounts its own /etc/resolv.conf. Redirect that one filesystem
# operation so the production script can be exercised without changing it.
sed 's|/etc/resolv.conf|/tmp/ap-resolv.conf|g' \
	/w/package/network/config/naoki66-ap-defaults/files/99-naoki66-ap > /tmp/ap-defaults.sh
ap=/tmp/ap-defaults.sh

seed_fresh_wireless() {
	cat > /etc/config/wireless <<'EOF'
config wifi-device 'radio0'
	option type 'mac80211'
	option band '2g'
	option channel '6'
	option disabled '0'

config wifi-iface 'default_radio0'
	option device 'radio0'
	option network 'lan'
	option mode 'ap'
	option ssid 'ImmortalWrt-2G'
	option disabled '0'

config wifi-device 'radio1'
	option type 'mac80211'
	option band '5g'

config wifi-iface 'default_radio1'
	option device 'radio1'
	option network 'lan'
	option mode 'ap'
	option ssid 'ImmortalWrt-5G'

config wifi-device 'radio2'
	option type 'mac80211'
	option band '6g'

config wifi-iface 'default_radio2'
	option device 'radio2'
	option network 'lan'
	option mode 'ap'
	option ssid 'ImmortalWrt-6G'
EOF
}

assert_xr1710g_radio_defaults() {
	[ "$(uci get wireless.radio0)" = wifi-device ]
	[ "$(uci get wireless.radio0.disabled)" = 1 ]
	[ "$(uci get wireless.default_radio0)" = wifi-iface ]
	[ "$(uci get wireless.default_radio0.device)" = radio0 ]
	[ "$(uci get wireless.default_radio0.ssid)" = ImmortalWrt-2G ]
	[ "$(uci get wireless.default_radio0.disabled)" = 1 ]
	[ "$(uci get wireless.radio1.channel)" = 149 ]
	[ "$(uci get wireless.radio1.htmode)" = EHT160 ]
	[ "$(uci get wireless.radio1.he_su_beamformer)" = 1 ]
	[ "$(uci get wireless.radio1.eht_su_beamformer)" = 1 ]
	[ "$(uci get wireless.radio1.he_mu_beamformer)" = 0 ]
	[ "$(uci get wireless.radio1.eht_mu_beamformer)" = 0 ]
	[ "$(uci get wireless.radio1.tx_queue_data2_burst)" = 4.0 ]
	[ "$(uci get wireless.radio2.channel)" = 69 ]
	[ "$(uci get wireless.radio2.htmode)" = EHT320 ]
	[ "$(uci get wireless.radio2.he_6ghz_reg_pwr_type)" = 1 ]
	[ "$(uci get wireless.radio2.he_su_beamformer)" = 1 ]
	[ "$(uci get wireless.radio2.eht_su_beamformer)" = 1 ]
	[ "$(uci get wireless.radio2.he_mu_beamformer)" = 0 ]
	[ "$(uci get wireless.radio2.eht_mu_beamformer)" = 0 ]
	[ "$(uci get wireless.radio2.tx_queue_data2_burst)" = 6.0 ]
}

cat > /etc/config/network <<'EOF'
config device 'dummy'
	option name 'dummy0'
config device 'bridge'
	option name 'br-lan'
	option type 'bridge'
	list ports 'lan2'
	list ports 'lan3'
	list ports 'lan4'
	option vlan_filtering '1'
config bridge-vlan 'old_vlan'
	option device 'br-lan'
	option vlan '10'
	list ports 'lan2:u*'
config interface 'lan'
	option device 'br-lan'
	option proto 'static'
	option ipaddr '192.168.50.1'
	option netmask '255.255.255.0'
	option gateway '192.168.50.254'
	list dns '192.168.50.254'
	option auto '0'
	option disabled '1'
	option defaultroute '0'
	option peerdns '0'
	option defaultreqopts '0'
	option ip6assign '60'
config interface 'wan'
	option device 'wan'
	option proto 'pppoe'
config interface 'wan6'
	option device '@wan'
	option proto 'dhcpv6'
EOF

# Fresh XR1710G radio defaults (before network.lan.naoki66_ap is set):
# radio0/default_radio0 are disabled but preserved, 5G/6G use US 149/69 EHT160/EHT320.
seed_fresh_wireless
sh /tmp/ap-wireless.sh
assert_xr1710g_radio_defaults

for board in gemtek,xr1710g gemtek,xr1710g-ubi; do
	printf '%s\n' "$board" > /tmp/sysinfo/board_name
	seed_fresh_wireless
	sh /w/target/linux/airoha/an7581/base-files/etc/uci-defaults/17-xr1710g-wifi-defaults
	assert_xr1710g_radio_defaults
	[ "$(uci get wireless.radio0.country)" = US ]
	[ "$(uci get wireless.radio1.country)" = US ]
	[ "$(uci get wireless.radio2.country)" = US ]
done
printf 'gemtek,xr1710g\n' > /tmp/sysinfo/board_name

cat > /etc/config/dhcp <<'EOF'
config dhcp 'lan'
	option interface 'lan'
	option ra 'server'
	option dhcpv6 'server'
config dhcp 'wan'
	option interface 'wan'
config dhcp 'guest'
	option interface 'guest'
	option ra 'server'
	option dhcpv6 'server'
	option ndp 'relay'
EOF
cat > /etc/config/luci <<'EOF'
config core 'main'
	option mediaurlbase '/luci-static/argon'
config internal 'themes'
	option Argon '/luci-static/argon'
EOF
sh "$ap"
[ "$(uci get luci.main.mediaurlbase)" = /luci-static/bootstrap ]
! uci -q get luci.themes.Argon
[ "$(uci get network.lan.proto)" = dhcp ]
[ "$(uci get network.lan.auto)" = 1 ]
[ "$(uci get network.lan.defaultroute)" = 1 ]
[ "$(uci get network.lan.peerdns)" = 1 ]
[ "$(uci get network.lan.defaultreqopts)" = 1 ]
! uci -q get network.lan.disabled
! uci -q get network.lan.gateway
! uci -q get network.lan.dns
[ "$(uci get network.bridge.ports)" = 'lan2 lan3 lan4 wan' ]
[ "$(uci get network.bridge.vlan_filtering)" = 0 ]
! uci -q get network.old_vlan
[ "$(uci get network.dummy.name)" = dummy0 ]
! uci -q get network.wan
! uci -q get network.wan6
! uci -q get network.lan.ipaddr
! uci -q get network.lan.ip6assign
[ "$(uci get network.lan6.proto)" = dhcpv6 ]
[ "$(uci get network.lan6.reqprefix)" = no ]
for section in lan wan guest; do
	[ "$(uci get dhcp.$section.ignore)" = 1 ]
	for option in ra dhcpv6 ndp; do
		[ "$(uci get dhcp.$section.$option)" = disabled ]
	done
done
for service in dnsmasq odhcpd firewall miniupnpd; do
	grep -qx "$service stop" /tmp/ap-service-actions
	grep -qx "$service disable" /tmp/ap-service-actions
done
[ "$(readlink /tmp/ap-resolv.conf)" = /tmp/resolv.conf.d/resolv.conf.auto ]
[ "$(uci get wireless.radio0.disabled)" = 1 ]
[ "$(uci get wireless.default_radio0.disabled)" = 1 ]

# AP -> AP restores upstream addressing while preserving configured VLANs,
# manually re-enabled radio0, and custom 5G/6G channels across both defaults scripts.
uci set network.lan.proto=static
uci set network.lan.ipaddr=192.168.1.10
uci set network.lan.device=br-lan.20
uci set network.lan.defaultroute=0
uci set network.lan.peerdns=0
uci set network.bridge.vlan_filtering=1
uci del_list network.bridge.ports=wan
uci set network.ssid_vlan=bridge-vlan
uci set network.ssid_vlan.device=br-lan
uci set network.ssid_vlan.vlan=20
uci add_list network.ssid_vlan.ports=lan2:t
uci add_list network.ssid_vlan.ports=lan3:u*
uci commit network
uci set wireless.radio0.disabled=0
uci set wireless.default_radio0.disabled=0
uci set wireless.radio0.channel=6
uci set wireless.radio0.txpower=16
uci set wireless.radio1.channel=36
uci set wireless.radio2.channel=37
uci set wireless.radio2.eht_su_beamformer=0
uci commit wireless
wireless_before=$(uci export wireless)
sh /tmp/ap-wireless.sh
[ "$(uci export wireless)" = "$wireless_before" ]
sh /w/target/linux/airoha/an7581/base-files/etc/uci-defaults/17-xr1710g-wifi-defaults
[ "$(uci export wireless)" = "$wireless_before" ]
sh "$ap"
[ "$(uci export wireless)" = "$wireless_before" ]
[ "$(uci get wireless.radio0.disabled)" = 0 ]
[ "$(uci get wireless.default_radio0.disabled)" = 0 ]
[ "$(uci get wireless.radio1.channel)" = 36 ]
[ "$(uci get wireless.radio2.channel)" = 37 ]
[ "$(uci get network.lan.proto)" = dhcp ]
! uci -q get network.lan.ipaddr
[ "$(uci get network.lan.defaultroute)" = 1 ]
[ "$(uci get network.lan.peerdns)" = 1 ]
[ "$(uci get network.lan.device)" = br-lan.20 ]
[ "$(uci get network.bridge.vlan_filtering)" = 1 ]
[ "$(uci get network.bridge.ports)" = 'lan2 lan3 lan4' ]
[ "$(uci get network.ssid_vlan.vlan)" = 20 ]
[ "$(uci get network.ssid_vlan.ports)" = 'lan2:t lan3:u*' ]
before=$(uci export network)
sh "$ap"
[ "$(uci export network)" = "$before" ]
# An adopted AP is owned by the controller. Its next firmware upgrade restores
# this uci-defaults script, but the controller's lan/lan6 addressing and bridge
# VLANs must survive: only the service policy is reasserted.
cat > /etc/config/ac <<'EOF'
config agent 'agent'
	option enabled '1'
	option ac_addr '10.10.30.5:8090'
EOF
uci set network.lan.proto=static
uci set network.lan.ipaddr=10.10.10.250
uci set network.lan.device=br-lan.1
uci set network.lan6='interface'
uci set network.lan6.device=br-lan.6
uci set network.lan6.proto=static
uci set network.lan6.ipaddr=10.10.60.250
uci commit network
before=$(uci export network)
sh "$ap"
[ "$(uci export network)" = "$before" ]
rm -f /etc/config/ac

# Hotplug 30-mt7996-5g6g-tuning writes implicit_txbf=1 and AQL limits only on XR1710G add events.
printf '0\n' > /tmp/mock-debugfs-ieee80211/phy0/mt76/implicit_txbf
: > /tmp/mock-debugfs-ieee80211/phy0/aql_txq_limit
ACTION=remove DEVICENAME=phy0 sh /tmp/ap-tuning.sh
[ "$(cat /tmp/mock-debugfs-ieee80211/phy0/mt76/implicit_txbf)" = 0 ]
[ ! -s /tmp/mock-debugfs-ieee80211/phy0/aql_txq_limit ]

printf 'gemtek,xg2010g-ubi\n' > /tmp/sysinfo/board_name
ACTION=add DEVICENAME=phy0 sh /tmp/ap-tuning.sh
[ "$(cat /tmp/mock-debugfs-ieee80211/phy0/mt76/implicit_txbf)" = 0 ]
[ ! -s /tmp/mock-debugfs-ieee80211/phy0/aql_txq_limit ]

for board in gemtek,xr1710g gemtek,xr1710g-ubi; do
	printf '%s\n' "$board" > /tmp/sysinfo/board_name
	printf '0\n' > /tmp/mock-debugfs-ieee80211/phy0/mt76/implicit_txbf
	: > /tmp/mock-debugfs-ieee80211/phy0/aql_txq_limit
	ACTION=add DEVICENAME=phy0 sh /tmp/ap-tuning.sh
	[ "$(cat /tmp/mock-debugfs-ieee80211/phy0/mt76/implicit_txbf)" = 1 ]
	grep -Eq '^[0-3] [0-9]+ [0-9]+$' /tmp/mock-debugfs-ieee80211/phy0/aql_txq_limit
done

rm -rf /tmp/mock-debugfs-ieee80211/phy0
ACTION=add DEVICENAME=phy0 sh /tmp/ap-tuning.sh

echo 'AP defaults: migration, radio0 disabled/preserved, 5G/6G tuning, and idempotence passed'
echo 'AC-managed AP keeps controller network across an upgrade'
