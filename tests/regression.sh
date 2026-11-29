#!/bin/bash
# Isolated filesystem, fake service/firewall, real Xray config parser when XRAY_TEST_BIN is supplied.
set -eo pipefail
repo=$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export TEST_STATE="$scratch/state"
mkdir -p "$TEST_STATE"
is_core=xray
is_core_dir="$scratch/install"
is_sh_dir="$repo"
is_conf_dir="$is_core_dir/conf"
is_config_json="$is_core_dir/config.json"
is_log_dir="$scratch/log"
mkdir -p "$is_conf_dir" "$is_log_dir" "$is_core_dir/bin"
if [[ -z ${XRAY_TEST_BIN:-} ]]; then
    echo 'XRAY_TEST_BIN must point to an official Xray test runtime' >&2
    exit 1
fi
is_core_bin="$XRAY_TEST_BIN"
case "$(uname -s)" in
    MINGW*|MSYS*)
        jq() { command jq -b "$@"; }
        export XRAY_LOCATION_ASSET="$(cygpath -w "${is_core_bin%/*}")"
        export TEST_STATE="$(cygpath -m "$TEST_STATE")"
        is_log_dir=$(cygpath -m "$is_log_dir")
        ;;
    *) export XRAY_LOCATION_ASSET="${is_core_bin%/*}" ;;
esac
if ! command -v flock >/dev/null; then
    echo 'NOTE: flock unavailable here; concurrent locking is exercised on Linux CI.'
    flock() { return 0; }
fi
systemctl() {
    case "$1" in
        is-active) [[ -f "$TEST_STATE/active" ]] ;;
        restart|start)
            echo "$1" >> "$TEST_STATE/service.commands"
            if [[ -f "$TEST_STATE/fail-start" ]]; then rm "$TEST_STATE/fail-start"; return 1; fi
            touch "$TEST_STATE/active"
            ;;
        stop) rm -f "$TEST_STATE/active" ;;
        *) return 0 ;;
    esac
}
iptables() { python "$repo/tests/fake_firewall.py" v4 "$@"; }
ip6tables() { python "$repo/tests/fake_firewall.py" v6 "$@"; }
nft() { printf '%s\n' '{"nftables":[]}'; }
. <(sed '/^cmd=/,$d' "$repo/src/init.sh")
for module in runtime firewall core maintenance routing diagnostics status export menus download; do
    # Match init.sh: declarations in a sourced module must survive load() returning.
    load "$module.sh"
done
check() { if ! "$@"; then printf 'FAIL: %s\n' "$*" >&2; exit 1; fi; }
pass() { printf 'PASS: %s\n' "$*"; }
check test "$("$is_core_bin" version | awk 'NR==1 {print $2}')" = 26.3.27
pass 'real regression runtime is the fixed Xray 26.3.27'
. "$repo/tests/listener_checks.sh"
get_ip() { ip=203.0.113.10; }
get_ipv6() { ipv6=2001:db8::10; }
get_port() { tmp_port=443; }
get_pbk
uuid=$("$is_core_bin" uuid)
port=443
v4_sni=us.kjwing.com
v6_sni=example.org
v4_short_ids='["12345678","abcdef1234567890"]'
v6_short_ids='["87654321","1234567890abcdef"]'
v4_path='/api/v3/updates'
# Bootstrap uses the same generator but no interactive installation prompts.
config_staging=1
_create server VLESS-REALITY
_create config.json
config_staging=0
validate_config
touch "$TEST_STATE/active"
firewall_sync
pass 'generated dual-stack REALITY/Vision/XHTTP server is accepted by the real core'
check jq -e 'any(.inbounds[]; .tag=="public_443_v4" and .listen=="203.0.113.10") and any(.inbounds[]; .tag=="public_443_v6" and .streamSettings.sockopt.v6only==true)' "$is_conf_dir/VLESS-REALITY-443.json"
if [[ $(uname -s) == Linux ]]; then
    check python "$repo/tests/check_listener_families.py" "$is_core_bin" "$is_conf_dir/VLESS-REALITY-443.json"
fi

node_file="$is_conf_dir/VLESS-REALITY-443.json"
protected=$(jq -c '.inbounds | map(del(.tag, .listen, .settings.fallbacks, .streamSettings.sockopt.v6only))' "$node_file")
legacy=$(jq '(.inbounds[] | select(.tag=="public_443_v4")).listen="0.0.0.0" | (.inbounds[] | select(.tag=="public_443_v6")).streamSettings.sockopt |= del(.v6only)' "$node_file")
printf '%s\n' "$legacy" > "$node_file"
printf '%s\n' 1 > "$is_core_dir/.schema-version"
check migrate_installation
check test "$protected" = "$(jq -c '.inbounds | map(del(.tag, .listen, .settings.fallbacks, .streamSettings.sockopt.v6only))' "$node_file")"
check jq -e 'any(.inbounds[]; .tag=="public_443_v4" and .listen=="203.0.113.10") and any(.inbounds[]; .tag=="public_443_v6" and .streamSettings.sockopt.v6only==true)' "$node_file"
pass 'listener migration separates families and preserves all REALITY, XMUX and performance fields'

# A failure after the IPv4 swap must restore the real chains in both families.
test_change_port() {
    local json
    json=$(jq '(.inbounds[] | select(.streamSettings.security=="reality")).port=8443' "$is_conf_dir/VLESS-REALITY-443.json") || return 1
    atomic_json "$is_conf_dir/VLESS-REALITY-443.json" "$json"
}
touch "$TEST_STATE/fail-v6-swap"
if config_transaction test_change_port; then echo 'FAIL: partial firewall failure accepted'; exit 1; fi
check jq -e '.inbounds[0].port==443' "$is_conf_dir/VLESS-REALITY-443.json"
for family in v4 v6; do
    check jq -e '. as $s | $s[$s["XRAY-SCRIPT"][0][-1]] as $rules |
        any($rules[]; index("443")!=null and .[-1]=="ACCEPT") and
        all($rules[]; index("8443")==null)' "$TEST_STATE/$family.json"
done
pass 'partial IPv6 commit failure restores IPv4 and IPv6 rules despite the old signature'
active_chain=$(jq -r '.["XRAY-SCRIPT"][0][-1]' "$TEST_STATE/v4.json")
iptables -w 5 -F "$active_chain"
iptables -w 5 -A "$active_chain" -p tcp --dport 8443 -j ACCEPT
printf '2\n' > "$is_core_dir/.schema-version"
check migrate_installation
check jq -e '. as $s | $s[$s["XRAY-SCRIPT"][0][-1]] as $rules |
    any($rules[]; index("443")!=null and .[-1]=="ACCEPT") and
    all($rules[]; index("8443")==null)' "$TEST_STATE/v4.json"
pass 'schema upgrade repairs a stale firewall chain left by a previous release'

original=$(configuration_content "$is_core_dir")
check config_transaction set_outbound_strategy UseIPv6
check test "$(outbound_strategy)" = UseIPv6
check migrate_installation
check test "$(outbound_strategy)" = UseIPv6
pass 'user outbound choice survives startup migration'
check config_transaction set_outbound_strategy HappyEyeballs4
check test "$(outbound_strategy)" = HappyEyeballs4
check jq -e '.outbounds[] | select(.tag=="direct") | .settings.domainStrategy=="AsIs" and .settings.targetStrategy=="AsIs" and .streamSettings.sockopt.domainStrategy=="UseIP" and .streamSettings.sockopt.happyEyeballs.tryDelayMs==250' "$is_config_json"
pass 'real core accepts dual-stack racing without pre-resolving to a single address'

before=$(configuration_content "$is_core_dir")
touch "$TEST_STATE/fail-start"
if config_transaction set_outbound_strategy UseIPv4; then echo 'FAIL: restart failure was hidden'; exit 1; fi
check test "$before" = "$(configuration_content "$is_core_dir")"
check service_active
pass 'failed restart restores previous config and service'

invalid_change() { printf '{broken json' > "$is_config_json"; }
if config_transaction invalid_change; then echo 'FAIL: invalid config accepted'; exit 1; fi
check test "$before" = "$(configuration_content "$is_core_dir")"
pass 'invalid candidate never replaces the live config'

restarts=$(wc -l < "$TEST_STATE/service.commands")
check config_transaction set_outbound_strategy HappyEyeballs4
check test "$restarts" = "$(wc -l < "$TEST_STATE/service.commands")"
pass 'unchanged operation skips restart'

rule1='{"type":"field","domain":["domain:example.com"],"outboundTag":"direct"}'
rule2='{"type":"field","domain":["full:example.org"],"outboundTag":"block"}'
check config_transaction rules_apply add 0 "$rule1"
check config_transaction rules_apply add 0 "$rule2"
check config_transaction rules_apply move 1 null 0
check jq -e '.[0].domain[0]=="full:example.org"' "$is_custom_rules_file"
check config_transaction rules_apply edit 0 "$rule1"
check config_transaction rules_apply delete 1
check jq -e 'length==1 and .[0].domain[0]=="domain:example.com"' "$is_custom_rules_file"
pass 'routing add/edit/move/delete updates both saved and effective rules'

. "$repo/tests/interactive_checks.sh"

get_pbk
transport_uuid=$("$is_core_bin" uuid)
check relay_generate_vlessenc
check config_transaction relay_apply_landing "$transport_uuid" "$vlessenc_decryption" 30001 "$vlessenc_encryption" 203.0.113.10 203.0.113.20
check python -c 'import json,os; from pathlib import Path; s=json.loads((Path(os.environ["TEST_STATE"])/"v4.json").read_text()); c=s["XRAY-SCRIPT"][0][-1]; rules=s[c]; assert rules[0]==["-p","tcp","-s","203.0.113.20/32","--dport","30001","-j","ACCEPT"]; assert rules[1]==["-p","tcp","--dport","30001","-j","DROP"]; assert s["FORWARD"]==[["-j","EXISTING-FORWARD"]]; assert s["OTHER-APP"]==[["-j","RETURN"]]; assert ["-p","tcp","--dport","22","-j","ACCEPT"] in s["INPUT"]'
# Test landing NAT v4 Plan 1 (VLESS Encryption random + 1-RTT Padding) entry alongside original relay-in interconnection
check relay_generate_vlessenc_entry random
check grep -q '^mlkem768x25519plus.random.0rtt.' <<< "$entry_vlessenc_encryption"
entry_test_uuid=$("$is_core_bin" uuid)
check config_transaction relay_apply_landing "$transport_uuid" "$vlessenc_decryption" 30001 "$vlessenc_encryption" 203.0.113.10 203.0.113.20 30001 30002 40002 "$entry_test_uuid" "$entry_vlessenc_decryption" "$entry_vlessenc_encryption"
check jq -e '.inbounds | length == 2 and .[0].tag == "relay-in" and .[0].port == 30001 and .[1].tag == "relay-entry-v4" and .[1].port == 30002 and .[1].protocol == "vless" and .[1].settings.clients[0].id == "'"$entry_test_uuid"'" and (.[1].settings.clients[0].flow | not) and (.[1].settings.decryption | startswith("mlkem768x25519plus.random.600s.100-111-1111.75-0-111.50-0-3333.")) and .[1].streamSettings.network == "raw" and .[1].streamSettings.security == "none" and .[1].sniffing.routeOnly == true' "$is_conf_dir/99_relay_in.json"
check python -c 'import json,os; from pathlib import Path; s=json.loads((Path(os.environ["TEST_STATE"])/"v4.json").read_text()); c=s["XRAY-SCRIPT"][0][-1]; rules=s[c]; assert rules[0]==["-p","tcp","-s","203.0.113.20/32","--dport","30001","-j","ACCEPT"]; assert rules[1]==["-p","tcp","--dport","30001","-j","DROP"]; assert rules[2]==["-p","tcp","--dport","30002","-j","ACCEPT"]'
if close_port 30002; then echo "FAIL: managed entry_listen_port allowed manual close"; exit 1; fi
entry_file="$is_conf_dir/99_relay_in.json"
atomic_json "$entry_file" "$(jq '(.inbounds[] | select(.tag=="relay-entry-v4") | .settings.clients[]) += {flow:"xtls-rprx-vision"}' "$entry_file")"
printf '3\n' > "$is_core_dir/.schema-version"
check migrate_installation
check test "$(cat "$is_core_dir/.schema-version")" = 5
check jq -e 'all(.inbounds[] | select(.tag=="relay-entry-v4") | .settings.clients[]; has("flow")|not) and any(.inbounds[] | select(.tag=="relay-in") | .settings.clients[]; .flow=="xtls-rprx-vision")' "$entry_file"
entry_after=$(cat "$entry_file")
check migrate_installation
check test "$(cat "$entry_file")" = "$entry_after"
pass 'schema 3 public entry loses stale Vision flow, preserves inter-server Vision and migrates idempotently'
# Schema 4 -> 5 migration: legacy maxConcurrency "16-32" -> maxConnections "2-3", preserving custom overrides.
xmux_node="$is_conf_dir/VLESS-REALITY-443.json"
atomic_json "$xmux_node" "$(jq '(.inbounds[] | select(.streamSettings.network=="xhttp") | .streamSettings.xhttpSettings.xmux) |= (del(.maxConnections) | .maxConcurrency = "16-32")' "$xmux_node")"
printf '4\n' > "$is_core_dir/.schema-version"
check migrate_installation
check test "$(cat "$is_core_dir/.schema-version")" = 5
check jq -e 'any(.inbounds[]; .streamSettings.network=="xhttp" and .streamSettings.xhttpSettings.xmux.maxConnections=="2-3" and (.streamSettings.xhttpSettings.xmux | has("maxConcurrency") | not))' "$xmux_node"
xmux_after=$(cat "$xmux_node")
check migrate_installation
check test "$(cat "$xmux_node")" = "$xmux_after"
# Custom maxConcurrency must not be overwritten by migration.
atomic_json "$xmux_node" "$(jq '(.inbounds[] | select(.streamSettings.network=="xhttp") | .streamSettings.xhttpSettings.xmux) |= (del(.maxConnections) | .maxConcurrency = "4-8")' "$xmux_node")"
printf '4\n' > "$is_core_dir/.schema-version"
check migrate_installation
check jq -e 'any(.inbounds[]; .streamSettings.network=="xhttp" and .streamSettings.xhttpSettings.xmux.maxConcurrency=="4-8" and (.streamSettings.xhttpSettings.xmux | has("maxConnections") | not))' "$xmux_node"
atomic_json "$xmux_node" "$xmux_after"
pass 'schema 4 -> 5 migrates default XMUX maxConcurrency to maxConnections idempotently and preserves custom values'
check config_transaction relay_apply_remove landing
check config_transaction relay_apply_line 203.0.113.20 30001 "$transport_uuid" "$vlessenc_encryption" "$("$is_core_bin" uuid)"
check jq -e '.routing.rules[0].ip==["geoip:private"] and .routing.rules[1].outboundTag=="relay-out"' "$is_config_json"
check jq -e '.outbounds[] | select(.tag == "relay-out" and .settings.address == "203.0.113.20")' "$is_config_json"

# Domain validation and link parsing tests
check relay_validate_host "203.0.113.20"
check relay_validate_host "nat.example.com"
check relay_validate_host "my-vps.duckdns.org"
if relay_validate_host "invalid host" || relay_validate_host "999.999.999.999" || relay_validate_host "-bad.com"; then
    echo "FAIL: invalid host incorrectly accepted"
    exit 1
fi
domain_test_profile=$(relay_build_profile "$transport_uuid" "nat.example.com" 30005 "$vlessenc_encryption")
check relay_parse_profile "$domain_test_profile"
check test "$parsed_landing_ip" = "nat.example.com"
check test "$parsed_landing_port" = "30005"
check test -z "$parsed_entry_port"
entry_test_profile=$(relay_build_profile "$transport_uuid" "nat.example.com" 30005 "$vlessenc_encryption" 40005 "$entry_test_uuid" "$entry_vlessenc_encryption")
check relay_parse_profile "$entry_test_profile"
check test "$parsed_entry_port" = "40005"
check test "$parsed_entry_uuid" = "$entry_test_uuid"
check test "$parsed_entry_encryption" = "$entry_vlessenc_encryption"
if relay_parse_profile "$(jq -c '.nat_ipv4.port=70000' <<< "$entry_test_profile")" || relay_parse_profile "$(jq -c '.nat_ipv4.port=0' <<< "$entry_test_profile")"; then
    echo "FAIL: invalid entry_port accepted by relay_parse_profile"
    exit 1
fi

# Multi-landing binding tests: add second landing machine with domain name
landing2_tuuid=$("$is_core_bin" uuid)
landing2_cuuid=$("$is_core_bin" uuid)
check config_transaction relay_apply_line nat-jp.example.com 30002 "$landing2_tuuid" "$vlessenc_encryption" "$landing2_cuuid" "日本落地"
landings_check=$(relay_get_landings)
check test "$(jq -r 'length' <<< "$landings_check")" = "2"
check jq -e '.outbounds[] | select(.tag == "relay-out" and .settings.address == "203.0.113.20")' "$is_config_json"
check jq -e '.outbounds[] | select(.tag == "relay-out-2" and .settings.address == "nat-jp.example.com")' "$is_config_json"
check jq -e '.routing.rules[] | select(.outboundTag == "relay-out-2" and (.user | index("relay-2-vision-v4")))' "$is_config_json"

# Failover tests with 2 landings: enabled, custom interval 30s, priority 2 -> 1 -> direct
check config_transaction relay_apply_failover "true" "30s" '["2", "1"]'
check jq -e '.observatory.probeInterval == "30s"' "$is_config_json"
check jq -e '.routing.balancers | length == 2' "$is_config_json"
check jq -e '.routing.balancers[0].tag == "relay-balancer-2" and .routing.balancers[0].fallbackTag == "loop-relay-1"' "$is_config_json"
check jq -e '.routing.balancers[1].tag == "relay-balancer-1" and .routing.balancers[1].fallbackTag == "direct"' "$is_config_json"
check jq -e '.outbounds[] | select(.tag == "loop-relay-1" and .protocol == "loopback")' "$is_config_json"
check jq -e '.routing.rules[] | select(.inboundTag == ["from-loop-relay-1"] and .balancerTag == "relay-balancer-1")' "$is_config_json"
check jq -e '.routing.rules[] | select((.user | index("relay-vision-v4")) and .balancerTag == "relay-balancer-1")' "$is_config_json"
check jq -e '.routing.rules[] | select((.user | index("relay-2-vision-v4")) and .balancerTag == "relay-balancer-2")' "$is_config_json"
check "$is_core_bin" run -test -config "$is_config_json"

# Failover toggle off: restores standard non-balancer outbounds and routing
check config_transaction relay_apply_failover "false" "60s" '["1", "2"]'
check test "$(jq -r '.observatory // empty' "$is_config_json")" = ""
check test "$(jq -r '.routing.balancers // empty' "$is_config_json")" = ""
check jq -e '.routing.rules[] | select(.outboundTag == "relay-out-2" and (.user | index("relay-2-vision-v4")))' "$is_config_json"
check "$is_core_bin" run -test -config "$is_config_json"

# Removal of second landing only
check config_transaction relay_apply_remove line "2"
landings_after_rm=$(relay_get_landings)
check test "$(jq -r 'length' <<< "$landings_after_rm")" = "1"
check jq -e '.outbounds[] | select(.tag == "relay-out" and .settings.address == "203.0.113.20")' "$is_config_json"
if jq -e '.outbounds[] | select(.tag == "relay-out-2")' "$is_config_json" >/dev/null; then
    echo 'FAIL: removed landing outbound still present'
    exit 1
fi

# Failover test with single landing: balancer with fallbackTag: direct
check config_transaction relay_apply_failover "true" "15s" '["1"]'
check jq -e '.observatory.probeInterval == "15s" and .observatory.probeUrl == "http://cp.cloudflare.com/generate_204"' "$is_config_json"
check jq -e '(.observatory.subjectSelector | index("relay-out")) and (.observatory.subjectSelector | index("relay-out-1"))' "$is_config_json"
check jq -e '.routing.balancers | length == 1' "$is_config_json"
check jq -e '.routing.balancers[0].tag == "relay-balancer-1" and .routing.balancers[0].fallbackTag == "direct"' "$is_config_json"
check jq -e '.routing.rules[] | select((.user | index("relay-vision-v4")) and .balancerTag == "relay-balancer-1")' "$is_config_json"
check "$is_core_bin" run -test -config "$is_config_json"

# Re-add landing 2, then remove landing 1 to verify surviving landing 2 routing & observatory
check config_transaction relay_apply_line nat-jp.example.com 30002 "$landing2_tuuid" "$vlessenc_encryption" "$landing2_cuuid" "日本落地"
check config_transaction relay_apply_remove line "1"
check config_transaction relay_apply_failover "true" "20s" '["2"]'
check jq -e '.observatory.probeInterval == "20s" and .observatory.probeUrl == "http://cp.cloudflare.com/generate_204"' "$is_config_json"
check jq -e '(.observatory.subjectSelector | index("relay-out-2"))' "$is_config_json"
check jq -e '.routing.balancers | length == 1' "$is_config_json"
check jq -e '.routing.balancers[0].tag == "relay-balancer-2" and .routing.balancers[0].fallbackTag == "direct"' "$is_config_json"
check jq -e '.routing.rules[] | select((.user | index("relay-2-vision-v4")) and (.user | index("relay-2-xhttp")) and .balancerTag == "relay-balancer-2")' "$is_config_json"
check "$is_core_bin" run -test -config "$is_config_json"

check config_transaction relay_apply_remove line
pass 'relay setup/removal preserves routing and firewall ownership with source guard'

restarts=$(wc -l < "$TEST_STATE/service.commands")
check close_port 443
check open_port 443
check test "$restarts" = "$(wc -l < "$TEST_STATE/service.commands")"
pass 'manual firewall changes do not restart the proxy'
. "$repo/tests/tcp_probe_checks.sh"
bash "$repo/tests/network_probe_checks.sh"
. "$repo/tests/fix_checks.sh"
. "$repo/tests/audit_checks.sh"
. "$repo/tests/status_checks.sh"
. "$repo/tests/entrypoint_checks.sh"

# The restored terminal layout keeps the original sections, labels and rich overview.
menu_output="$scratch/homepage.txt"
clear() { :; }
is_core_name=Xray
is_core_ver=26.3.27
is_sh_ver=$(sed -n 's/^is_sh_ver=\(v[0-9][0-9.]*\)$/\1/p' "$repo/xray.sh")
_ov_ip_blocked="${green}✓${none} "
_ov_sni_checked='us.kjwing.com|example.org'
is_main_menu <<< 0 > "$menu_output"
for label in '[基础]' '[UUID]' '[ v4 ]' '[ v6 ]' '[高级]' '[状态]' 节点管理 运行控制 杂项 '查看客户端配置' '查看运行状态'; do
    check grep -Fq "$label" "$menu_output"
done
check test "$_ov_uuid" = "$(jq -r '.inbounds[0].settings.clients[0].id' "$is_conf_dir/VLESS-REALITY-443.json")"
check test "$_ov_v4_sni" = us.kjwing.com
unset -f clear
pass 'original terminal overview, sections, numbering and exit behavior are restored'

release_fixture='{"tag_name":"v99.0.1","prerelease":false,"draft":false}'
curl() { touch "$scratch/release-queried"; printf '%s\n' "$release_fixture"; }
check get_latest_version core
check test "$latest_ver" = v26.3.27
check test ! -e "$scratch/release-queried"
check get_latest_version sh
check test "$latest_ver" = v99.0.1
check test -e "$scratch/release-queried"
release_fixture='{"tag_name":"v26.9.9","prerelease":true,"draft":false}'
if get_latest_version sh; then echo 'FAIL: prerelease accepted as stable'; exit 1; fi
release_fixture='{"tag_name":"v26.9.9","prerelease":false,"draft":true}'
if get_latest_version sh; then echo 'FAIL: draft accepted as stable'; exit 1; fi
unset -f curl
pass 'core never queries latest; script updates still reject prereleases and drafts'

fetch_file() { return 22; }
before=$(configuration_content "$is_core_dir")
if update_geodata; then echo 'FAIL: failed download reported success'; exit 1; fi
check test "$before" = "$(configuration_content "$is_core_dir")"
pass 'failed geodata download leaves service/config unchanged'

geo_fixture="$scratch/geodata"
mkdir -p "$geo_fixture"
for name in geoip.dat geosite.dat; do
    cp "${XRAY_TEST_BIN%/*}/$name" "$geo_fixture/$name"
    cp "$geo_fixture/$name" "$is_core_dir/bin/$name"
done
fetch_file() {
    case "$1" in
        */releases/latest) echo '{"tag_name":"test-release"}' > "$2" ;;
        *.sha256sum)
            local name="${1##*/}"; name=${name%.sha256sum}
            if [[ ${bad_checksum:-0} == 1 ]]; then printf '%064d\n' 0 > "$2"
            else sha256sum "$geo_fixture/$name" > "$2"; fi ;;
        *.dat) cp "$geo_fixture/${1##*/}" "$2" ;;
        *) return 22 ;;
    esac
}
restarts=$(wc -l < "$TEST_STATE/service.commands")
check update_geodata
check test "$restarts" = "$(wc -l < "$TEST_STATE/service.commands")"
bad_checksum=1
if update_geodata; then echo 'FAIL: corrupt geodata accepted'; exit 1; fi
for name in geoip.dat geosite.dat; do check cmp "$geo_fixture/$name" "$is_core_dir/bin/$name"; done
bad_checksum=0
pass 'unchanged geodata skips restart and bad checksums preserve both data files'

# Controlled file contents isolate replacement/rollback from protobuf parsing.
(
    validate_config() { return 0; }
    for name in geoip.dat geosite.dat; do printf 'candidate\n' > "$geo_fixture/$name"; done
    touch "$TEST_STATE/fail-start"
    if update_geodata; then echo 'FAIL: geodata restart failure hidden'; exit 1; fi
    for name in geoip.dat geosite.dat; do check cmp "${XRAY_TEST_BIN%/*}/$name" "$is_core_dir/bin/$name"; done
    check service_active
    check update_geodata
    for name in geoip.dat geosite.dat; do
        check cmp "$geo_fixture/$name" "$is_core_dir/bin/$name"
        check cmp "${XRAY_TEST_BIN%/*}/$name" "$is_core_dir/bin/$name.previous"
    done
) || exit 1
for name in geoip.dat geosite.dat; do cp "${XRAY_TEST_BIN%/*}/$name" "$is_core_dir/bin/$name"; done
pass 'geodata replacement keeps previous files and rolls back a failed service restart'

# The updater is exercised offline with intentional failure injection.
unset -f fetch_file
fixture="$scratch/fixtures"
check python "$repo/tests/update_fixtures.py" "$fixture" "$repo"
fetch_file() {
    printf '%s\n' "$1" >> "$scratch/update-requests"
    case "$1" in
        *.zip.dgst) cp "$fixture/${core_fixture:-core}.dgst" "$2" ;;
        *Xray-linux-*.zip) cp "$fixture/${core_fixture:-core}.zip" "$2" ;;
        *code.zip) cp "$fixture/${script_fixture:-sh.zip}" "$2" ;;
        *) return 22 ;;
    esac
}
real_bin="$is_core_bin"
is_core_bin="$is_core_dir/bin/xray"
# Simulate an existing older installation while keeping the real parser available.
printf '#!/bin/bash\nif [[ $1 == version ]]; then echo "Xray 26.2.6"; else exec %q "$@"; fi\n' "$real_bin" > "$is_core_bin"
chmod +x "$is_core_bin"
is_core_arch=64
is_core_repo=XTLS/Xray-core
is_sh_repo=Chen017/Xray
is_sh_ver=v2.5.4
old_hash=$(sha256sum "$is_core_bin" | cut -d' ' -f1)
if safe_update core v99.0.1; then echo 'FAIL: explicit non-pinned core accepted'; exit 1; fi
check test ! -e "$scratch/update-requests"
core_fixture=wrong-core
if safe_update core; then echo 'FAIL: mislabeled core binary accepted'; exit 1; fi
check test "$old_hash" = "$(sha256sum "$is_core_bin" | cut -d' ' -f1)"
core_fixture=core
touch "$TEST_STATE/fail-start"
if safe_update core; then echo 'FAIL: update restart failure hidden'; exit 1; fi
check test "$old_hash" = "$(sha256sum "$is_core_bin" | cut -d' ' -f1)"
check test "$old_hash" = "$(sha256sum "$is_core_bin.previous" | cut -d' ' -f1)"
check service_active
check safe_update core v26.3.27
check grep -q '26.3.27' "$is_core_bin"
check test "$old_hash" = "$(sha256sum "$is_core_bin.previous" | cut -d' ' -f1)"
check grep -q '/v26.3.27/Xray-linux-64.zip' "$scratch/update-requests"
requests=$(wc -l < "$scratch/update-requests")
check safe_update core
check test "$requests" = "$(wc -l < "$scratch/update-requests")"
pass 'core update enforces fixed tag/binary, skips current version and retains restart rollback'
is_core_bin="$real_bin"

is_sh_dir="$is_core_dir/sh"
is_sh_bin="$scratch/xray-command"
mkdir -p "$is_sh_dir"
echo 'is_sh_ver=v2.5.4' > "$is_sh_dir/xray.sh"
echo 'external patch sentinel' > "$is_sh_dir/ipquality_patch.sh"
ln -s "$is_sh_dir/xray.sh" "$is_sh_bin"
target_sh_ver=$(sed -n 's/^is_sh_ver=\(v[0-9][0-9.]*\)$/\1/p' "$repo/xray.sh")
script_fixture=bad-sh.zip
if safe_update sh "$target_sh_ver"; then echo 'FAIL: invalid script accepted'; exit 1; fi
check grep -q v2.5.4 "$is_sh_dir/xray.sh"
script_fixture=incomplete-sh.zip
if safe_update sh "$target_sh_ver"; then echo 'FAIL: incomplete script package accepted'; exit 1; fi
check grep -q v2.5.4 "$is_sh_dir/xray.sh"
script_fixture=sh.zip
atomic_json "$is_conf_dir/VLESS-REALITY-443.json" "$(jq '(.inbounds[] | select(.streamSettings.network=="xhttp") | .streamSettings.xhttpSettings.xmux) |= (del(.maxConnections) | .maxConcurrency = "16-32")' "$is_conf_dir/VLESS-REALITY-443.json")"
printf '4\n' > "$is_core_dir/.schema-version"
check safe_update sh "$target_sh_ver"
check grep -q "$target_sh_ver" "$is_sh_dir/xray.sh"
check grep -q 'external patch sentinel' "$is_sh_dir/ipquality_patch.sh"
check grep -q v2.5.4 "$is_core_dir/.previous/sh/xray.sh"
check test "$(cat "$is_core_dir/.schema-version")" = 5
check jq -e 'any(.inbounds[]; .streamSettings.network=="xhttp" and .streamSettings.xhttpSettings.xmux.maxConnections=="2-3" and (.streamSettings.xhttpSettings.xmux | has("maxConcurrency") | not))' "$is_conf_dir/VLESS-REALITY-443.json"
pass 'script update rejects bad syntax, keeps previous scripts, preserves external patch files and auto-migrates schema'

(
    . <(sed -n '/^download() {/,/^# get server ip/p' "$repo/install.sh")
    tmpcore="$scratch/bootstrap.zip"
    is_core_ok="$scratch/bootstrap.ok"
    is_core_ver=''
    _wget() {
        if [[ $* == *api.github.com* ]]; then echo 'FAIL: bootstrap queried latest' >&2; return 1; fi
        local target="${@: -1}"
        if [[ $* == *.dgst* ]]; then
            if [[ ${bootstrap_bad:-0} == 1 ]]; then printf 'SHA2-256= %064d\n' 0 > "$target"
            else cp "$fixture/core.dgst" "$target"; fi
        else
            [[ $* == *releases/download/v26.3.27/Xray-linux-64.zip* ]] || return 1
            cp "$fixture/core.zip" "$target"
        fi
    }
    check download core
    check cmp "$fixture/core.zip" "$is_core_ok"
    check validate_core_archive "$is_core_ok" "$scratch/bootstrap-valid"
    if validate_core_archive "$fixture/wrong-core.zip" "$scratch/bootstrap-wrong"; then
        echo 'FAIL: bootstrap accepted a custom core with a different version'; exit 1
    fi
    rm "$is_core_ok"
    bootstrap_bad=1
    if download core; then echo 'FAIL: bootstrap accepted bad checksum'; exit 1; fi
    check test ! -f "$is_core_ok"
    bootstrap_bad=0
    is_core_ver=v99.0.1
    if download core; then echo 'FAIL: bootstrap accepted a non-pinned override'; exit 1; fi
) || exit 1
pass 'bootstrap pins release, validates custom binary version and rejects incorrect checksum/override'

(
    . <(sed -n '/^pass_args() {/,/^# exit and remove tmpdir/p' "$repo/install.sh")
    preset_install_mode=""
    pass_args -m landing
    check test "$preset_install_mode" = "2"
    pass_args --landing
    check test "$preset_install_mode" = "2"
    pass_args -m standard
    check test "$preset_install_mode" = "1"
    pass_args --standard
    check test "$preset_install_mode" = "1"
    unset is_core_ver is_core_file
    pass_args -v 26.3.27
    check test "$is_core_ver" = v26.3.27
    if (pass_args --core-version v99.0.1); then echo 'FAIL: install CLI accepted a non-pinned core'; exit 1; fi

    test_mode=""
    prompt_input "请选择" test_mode "1" <<< ""
    check test "$test_mode" = "1"
    prompt_input "请选择" test_mode "1" <<< "2"
    check test "$test_mode" = "2"
) || exit 1
pass 'install mode CLI flags and interactive prompt resolve correctly'

# Stopped service and unsupported-core behavior must not be changed by settings.
systemctl stop xray
check config_transaction set_outbound_strategy UseIPv4
if service_active; then echo 'FAIL: stopped service was started'; exit 1; fi
touch "$TEST_STATE/active"
before=$(configuration_content "$is_core_dir")
old_binary="$scratch/old-core"
printf '#!/bin/bash\necho "Xray 1.8.4"\n' > "$old_binary"
chmod +x "$old_binary"
is_core_bin="$old_binary"
if config_transaction set_outbound_strategy HappyEyeballs4; then echo 'FAIL: old core accepted racing'; exit 1; fi
check test "$before" = "$(configuration_content "$is_core_dir")"
is_core_bin="$real_bin"
pass 'settings respect stopped service and reject unsupported Happy Eyeballs cores'

# Repair can regenerate deleted units even when the installation marker exists.
export XRAY_SYSTEMD_DIR="$scratch/units" XRAY_LOGROTATE_DIR="$scratch/logrotate"
crontab() {
    if [[ $1 == -l ]]; then cat "$TEST_STATE/cron"; else cat > "$TEST_STATE/cron"; fi
}
printf '0 4 * * * %s/update_geodata.sh\n0 5 * * * /other/update_geodata.sh\n' "$is_sh_dir" > "$TEST_STATE/cron"
logrotate() { return 0; }
check install_maintenance
check grep -q '/other/update_geodata.sh' "$TEST_STATE/cron"
if grep -q "$is_sh_dir/update_geodata.sh" "$TEST_STATE/cron"; then echo 'FAIL: old cron retained'; exit 1; fi
rm "$XRAY_SYSTEMD_DIR/xray-geodata.timer"
check install_maintenance force
check test -s "$XRAY_SYSTEMD_DIR/xray-geodata.timer"
check test -s "$XRAY_LOGROTATE_DIR/xray-script"
pass 'maintenance repair recreates units and removes only the owned cron job'

if [[ $(type -t flock) == file ]]; then
    (
        exec 9>"$is_core_dir/.operation.lock"
        flock 9
        touch "$TEST_STATE/locked"
        sleep 10
    ) &
    locker=$!
    for ((n=0; n<100; n++)); do [[ ! -f "$TEST_STATE/locked" ]] || break; sleep 0.05; done
    check test -f "$TEST_STATE/locked"
    before=$(configuration_content "$is_core_dir")
    if config_transaction set_outbound_strategy UseIPv6; then kill "$locker"; echo 'FAIL: concurrent write accepted'; exit 1; fi
    check test "$before" = "$(configuration_content "$is_core_dir")"
    kill "$locker"
    wait "$locker" 2>/dev/null || true
    pass 'real flock prevents a concurrent configuration write'
fi
echo 'All isolated regression checks passed.'
