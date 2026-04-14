#!/usr/bin/env bash
# xray-jq-forward-manager-range-delete.sh
# Use jq to generate Xray config safely.
# Supports single ports, port ranges, and deleting by port range.

set -Eeuo pipefail

XRAY_BIN="/usr/local/bin/xray"
XRAY_ETC_DIR="/usr/local/etc/xray"
XRAY_MAIN_CONFIG="${XRAY_ETC_DIR}/config.json"
XRAY_RULES_DIR="${XRAY_ETC_DIR}/rules"
XRAY_DB="${XRAY_RULES_DIR}/forwards.db"
XRAY_INSTALL_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
BLUE="\033[36m"
BOLD="\033[1m"
RESET="\033[0m"

msg()  { echo -e "${GREEN}[OK]${RESET} $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET} $*"; }
err()  { echo -e "${RED}[ERR]${RESET} $*" >&2; }
info() { echo -e "${BLUE}[INFO]${RESET} $*"; }

require_root() {
  [[ ${EUID} -eq 0 ]] || { err "请使用 root 运行此脚本。"; exit 1; }
}

check_systemd() {
  command -v systemctl >/dev/null 2>&1 || { err "未检测到 systemctl。"; exit 1; }
}

ensure_deps() {
  if ! command -v jq >/dev/null 2>&1; then
    warn "未检测到 jq，正在尝试安装..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update && apt-get install -y jq
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y jq
    elif command -v yum >/dev/null 2>&1; then
      yum install -y epel-release jq || yum install -y jq
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache jq
    else
      err "无法自动安装 jq，请手动安装后重试。"
      exit 1
    fi
  fi
}

ensure_dirs() {
  mkdir -p "${XRAY_ETC_DIR}" "${XRAY_RULES_DIR}"
  touch "${XRAY_DB}"
}

service_exists() {
  systemctl list-unit-files | grep -q '^xray\.service'
}

xray_installed() {
  [[ -x "${XRAY_BIN}" ]]
}

make_json_tmp() {
  local tmp=""
  tmp="$(mktemp --suffix=.json 2>/dev/null || true)"
  if [[ -z "${tmp}" ]]; then
    tmp="/tmp/xray-test-$$-$(date +%s).json"
    : > "${tmp}"
  fi
  printf '%s\n' "${tmp}"
}

make_txt_tmp() {
  mktemp 2>/dev/null || echo "/tmp/xray-tmp-$$-$(date +%s)"
}

validate_port() {
  local p="${1:-}"
  [[ "${p}" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

validate_proto() {
  local p="${1:-}"
  [[ "${p}" == "tcp" || "${p}" == "udp" || "${p}" == "tcp,udp" ]]
}

validate_port_or_range() {
  local s="${1:-}"
  if [[ "${s}" =~ ^[0-9]+$ ]]; then
    validate_port "${s}"
    return
  fi
  if [[ "${s}" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    local start="${BASH_REMATCH[1]}"
    local end="${BASH_REMATCH[2]}"
    validate_port "${start}" && validate_port "${end}" && (( start <= end ))
    return
  fi
  return 1
}

range_length() {
  local s="${1:-}"
  if [[ "${s}" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    echo $(( ${BASH_REMATCH[2]} - ${BASH_REMATCH[1]} + 1 ))
  else
    echo 1
  fi
}

same_range_shape() {
  local a="${1:-}" b="${2:-}"
  [[ "$(range_length "${a}")" == "$(range_length "${b}")" ]]
}

expand_ports() {
  local s="${1:-}"
  if [[ "${s}" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    local start="${BASH_REMATCH[1]}"
    local end="${BASH_REMATCH[2]}"
    local i
    for ((i=start; i<=end; i++)); do
      echo "${i}"
    done
  else
    echo "${s}"
  fi
}

normalize_host_for_display() {
  local h="${1:-}"
  if [[ "${h}" == *:* && "${h}" != \[*\] ]]; then
    printf '[%s]' "${h}"
  else
    printf '%s' "${h}"
  fi
}

choose_listen_host() {
  echo "请选择监听地址："
  echo "1) 0.0.0.0 (IPv4 全部网卡)"
  echo "2) :: (IPv6 全部网卡)"
  echo "3) 自定义地址"
  read -r -p "请输入选项 [1-3，默认1]: " host_choice

  case "${host_choice:-1}" in
    1) echo "0.0.0.0" ;;
    2) echo "::" ;;
    3)
      read -r -p "请输入监听地址: " custom_host
      [[ -n "${custom_host}" ]] || { err "监听地址不能为空。"; return 1; }
      echo "${custom_host}"
      ;;
    *) err "无效选项。"; return 1 ;;
  esac
}

port_in_use() {
  local listen_port="${1}"
  if command -v ss >/dev/null 2>&1; then
    ss -lntupH 2>/dev/null | awk -v p=":${listen_port}$" '$5 ~ p {found=1} END{exit !found}'
  else
    return 1
  fi
}

count_forwards() {
  [[ -s "${XRAY_DB}" ]] && wc -l < "${XRAY_DB}" | tr -d ' ' || echo 0
}

backup_rules() {
  ensure_dirs
  local backup="${XRAY_RULES_DIR}/forwards.db.bak.$(date +%Y%m%d-%H%M%S)"
  cp -f "${XRAY_DB}" "${backup}" 2>/dev/null || true
  echo "${backup}"
}

install_xray() {
  info "开始安装 Xray ..."
  bash -c "$(curl -L ${XRAY_INSTALL_URL})" @ install -u root
  rebuild_config
  systemctl daemon-reload || true
  systemctl enable xray || true
  systemctl restart xray || true
  msg "Xray 安装完成。"
}

update_xray() {
  info "开始更新 Xray ..."
  bash -c "$(curl -L ${XRAY_INSTALL_URL})" @ install -u root
  rebuild_config
  systemctl daemon-reload || true
  systemctl restart xray || true
  msg "Xray 更新完成。"
}

uninstall_xray() {
  read -r -p "确认卸载 Xray 吗？[y/N]: " yn
  case "${yn}" in
    y|Y|yes|YES) ;;
    *) warn "已取消。"; return ;;
  esac

  info "开始卸载 Xray ..."
  bash -c "$(curl -L ${XRAY_INSTALL_URL})" @ remove --purge || true
  rm -rf "${XRAY_RULES_DIR}" || true
  msg "Xray 卸载完成。"
}

rebuild_config() {
  ensure_dirs
  ensure_deps

  local tmp_json tmp_rules
  tmp_json="$(make_json_tmp)"
  tmp_rules="$(make_txt_tmp)"

  : > "${tmp_rules}"

  if [[ -s "${XRAY_DB}" ]]; then
    while IFS='|' read -r listen_host listen_port dest_host dest_port proto remark; do
      [[ -z "${listen_host}" || -z "${listen_port}" ]] && continue

      jq -cn \
        --arg listen_host "${listen_host}" \
        --argjson listen_port "${listen_port}" \
        --arg dest_host "${dest_host}" \
        --argjson dest_port "${dest_port}" \
        --arg proto "${proto}" \
        '{
          tag: ("pf_in_" + ($listen_port|tostring) + "_" + ($listen_host | gsub("[:\\.]"; "_") | gsub("[^A-Za-z0-9_]"; ""))),
          listen: $listen_host,
          port: $listen_port,
          protocol: "dokodemo-door",
          settings: {
            address: $dest_host,
            port: $dest_port,
            network: $proto,
            followRedirect: false
          }
        }' >> "${tmp_rules}"
      echo >> "${tmp_rules}"
    done < "${XRAY_DB}"
  fi

  jq -s '{
      log: {loglevel: "warning"},
      inbounds: .,
      outbounds: [
        {protocol: "freedom", tag: "direct"}
      ],
      routing: {
        domainStrategy: "AsIs",
        rules: [
          .[] | {
            type: "field",
            inboundTag: [.tag],
            outboundTag: "direct"
          }
        ]
      }
    }' "${tmp_rules}" > "${tmp_json}"

  if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool "${tmp_json}" >/dev/null || {
      err "生成的 JSON 语法无效。"
      echo "临时文件: ${tmp_json}"
      rm -f "${tmp_rules}"
      return 1
    }
  fi

  if [[ -x "${XRAY_BIN}" ]]; then
    if ! "${XRAY_BIN}" run -test -config "${tmp_json}"; then
      err "Xray 配置测试失败"
      echo "临时文件: ${tmp_json}"
      rm -f "${tmp_rules}"
      return 1
    fi
  fi

  install -m 644 "${tmp_json}" "${XRAY_MAIN_CONFIG}"
  chown root:root "${XRAY_MAIN_CONFIG}"
  rm -f "${tmp_json}" "${tmp_rules}"
}

list_forwards() {
  ensure_dirs
  if [[ ! -s "${XRAY_DB}" ]]; then
    warn "当前没有任何转发规则。"
    return
  fi

  echo
  echo -e "${BOLD}当前转发列表${RESET}"
  echo "-----------------------------------------------------------------------------------------------------------------"
  printf "%-5s %-18s %-10s %-28s %-10s %-10s %-24s\n" "序号" "监听地址" "监听端口" "目标地址" "目标端口" "协议" "备注"
  echo "-----------------------------------------------------------------------------------------------------------------"

  local i=0
  while IFS='|' read -r listen_host listen_port dest_host dest_port proto remark; do
    ((i+=1))
    printf "%-5s %-18s %-10s %-28s %-10s %-10s %-24s\n" \
      "${i}" "${listen_host}" "${listen_port}" "${dest_host}" "${dest_port}" "${proto}" "${remark:--}"
  done < "${XRAY_DB}"

  echo "-----------------------------------------------------------------------------------------------------------------"
}

add_forward_interactive() {
  ensure_dirs

  local listen_host listen_port_input dest_host dest_port_input proto remark
  listen_host="$(choose_listen_host)" || return 1

  read -r -p "请输入本机监听端口或端口段(例如 9443 或 10000-10010): " listen_port_input
  validate_port_or_range "${listen_port_input}" || { err "监听端口或端口段无效。"; return 1; }

  read -r -p "请输入目标地址(IP/IPv6/域名): " dest_host
  [[ -n "${dest_host}" ]] || { err "目标地址不能为空。"; return 1; }

  read -r -p "请输入目标端口或端口段(例如 9443 或 10000-10010): " dest_port_input
  validate_port_or_range "${dest_port_input}" || { err "目标端口或端口段无效。"; return 1; }

  same_range_shape "${listen_port_input}" "${dest_port_input}" || {
    err "监听端口和目标端口的数量必须一致。例如 10000-10010 对应 20000-20010，或单端口对单端口。"
    return 1
  }

  echo "请选择协议："
  echo "1) tcp"
  echo "2) udp"
  echo "3) tcp,udp"
  read -r -p "请输入选项 [1-3]: " proto_choice
  case "${proto_choice}" in
    1) proto="tcp" ;;
    2) proto="udp" ;;
    3) proto="tcp,udp" ;;
    *) err "无效选项。"; return 1 ;;
  esac

  read -r -p "备注(可留空): " remark
  remark="${remark//|/_}"

  mapfile -t listen_ports < <(expand_ports "${listen_port_input}")
  mapfile -t dest_ports < <(expand_ports "${dest_port_input}")

  local i lp dp added=0
  local tmp_before
  tmp_before="$(make_txt_tmp)"
  cp -f "${XRAY_DB}" "${tmp_before}"

  for i in "${!listen_ports[@]}"; do
    lp="${listen_ports[$i]}"
    dp="${dest_ports[$i]}"

    if port_in_use "${lp}"; then
      warn "检测到端口 ${lp} 可能已被占用。"
      ss -lntup 2>/dev/null | grep -E "[:\]]${lp}\b" || true
      read -r -p "仍然继续添加该端口规则吗？[y/N]: " force_yes
      case "${force_yes}" in
        y|Y|yes|YES) ;;
        *) warn "已跳过 ${lp} -> ${dp}"; continue ;;
      esac
    fi

    if grep -Fq "${listen_host}|${lp}|" "${XRAY_DB}"; then
      warn "规则已存在，已跳过：${listen_host}:${lp}"
      continue
    fi

    echo "${listen_host}|${lp}|${dest_host}|${dp}|${proto}|${remark}" >> "${XRAY_DB}"
    ((added+=1))
  done

  if (( added == 0 )); then
    warn "没有新增任何规则。"
    rm -f "${tmp_before}"
    return 0
  fi

  if ! rebuild_config; then
    warn "配置重建失败，正在回滚本次新增规则。"
    cp -f "${tmp_before}" "${XRAY_DB}"
    rm -f "${tmp_before}"
    return 1
  fi

  rm -f "${tmp_before}"
  systemctl daemon-reload || true
  systemctl restart xray || true

  if [[ "${listen_port_input}" == *-* || "${dest_port_input}" == *-* ]]; then
    msg "端口段转发已添加 ${added} 条：$(normalize_host_for_display "${listen_host}"):${listen_port_input} -> $(normalize_host_for_display "${dest_host}"):${dest_port_input} (${proto})"
  else
    msg "转发已添加：$(normalize_host_for_display "${listen_host}"):${listen_port_input} -> $(normalize_host_for_display "${dest_host}"):${dest_port_input} (${proto})"
  fi
}

delete_forward() {
  ensure_dirs
  [[ -s "${XRAY_DB}" ]] || { warn "当前没有任何转发规则。"; return; }

  list_forwards
  echo
  read -r -p "请输入要删除的序号: " idx
  [[ "${idx}" =~ ^[0-9]+$ ]] || { err "序号无效。"; return; }

  local total
  total="$(count_forwards)"
  (( idx >= 1 && idx <= total )) || { err "序号超出范围。"; return; }

  local backup
  backup="$(backup_rules)"

  local tmp
  tmp="$(make_txt_tmp)"
  awk -v n="${idx}" 'NR != n {print}' "${XRAY_DB}" > "${tmp}"
  mv "${tmp}" "${XRAY_DB}"

  rebuild_config
  systemctl restart xray || true
  msg "已删除第 ${idx} 条转发。备份：${backup}"
}

delete_by_port_range() {
  ensure_dirs
  [[ -s "${XRAY_DB}" ]] || { warn "当前没有任何转发规则。"; return; }

  local listen_host port_input
  listen_host="$(choose_listen_host)" || return 1

  read -r -p "请输入要删除的监听端口或端口段(例如 28001 或 28001-28010): " port_input
  validate_port_or_range "${port_input}" || { err "监听端口或端口段无效。"; return 1; }

  mapfile -t del_ports < <(expand_ports "${port_input}")

  local backup tmp removed=0 p
  backup="$(backup_rules)"
  tmp="$(make_txt_tmp)"
  cp -f "${XRAY_DB}" "${tmp}"

  for p in "${del_ports[@]}"; do
    local before after
    before="$(wc -l < "${tmp}" | tr -d ' ')"
    awk -F'|' -v h="${listen_host}" -v port="${p}" '!( $1 == h && $2 == port )' "${tmp}" > "${tmp}.new"
    mv "${tmp}.new" "${tmp}"
    after="$(wc -l < "${tmp}" | tr -d ' ')"
    (( removed += before - after ))
  done

  if (( removed == 0 )); then
    warn "未匹配到要删除的规则：$(normalize_host_for_display "${listen_host}"):${port_input}"
    rm -f "${tmp}"
    return 0
  fi

  cp -f "${tmp}" "${XRAY_DB}"
  rm -f "${tmp}"

  if ! rebuild_config; then
    warn "配置重建失败，正在回滚删除操作。"
    cp -f "${backup}" "${XRAY_DB}" 2>/dev/null || true
    rebuild_config || true
    return 1
  fi

  systemctl restart xray || true
  msg "已删除 ${removed} 条规则：$(normalize_host_for_display "${listen_host}"):${port_input}。备份：${backup}"
}

clear_forwards() {
  ensure_dirs
  read -r -p "确认清空全部转发规则吗？[y/N]: " yn
  case "${yn}" in
    y|Y|yes|YES) ;;
    *) warn "已取消。"; return ;;
  esac

  local backup
  backup="$(backup_rules)"

  : > "${XRAY_DB}"
  rebuild_config
  systemctl restart xray || true
  msg "全部转发规则已清空。备份：${backup}"
}

batch_import_help() {
  cat <<'EOF'
批量导入文件格式：
每行一条，支持以下两种格式之一：

格式1（推荐，含监听地址）：
listen_host|listen_port|dest_host|dest_port|proto|remark

格式2（兼容旧版，不含监听地址，默认 0.0.0.0）：
listen_port|dest_host|dest_port|proto|remark

说明：
- listen_port 和 dest_port 支持单端口或端口段
- 如果使用端口段，左右两边数量必须一致

示例：
0.0.0.0|9443|172.10.10.102|9443|tcp,udp|node1
0.0.0.0|28001-28010|172.10.10.102|28001-28010|tcp,udp|node-range
::|5353|2001:db8::10|5353|udp|dns6
EOF
}

batch_import_forwards() {
  ensure_dirs
  batch_import_help
  echo
  read -r -p "请输入批量导入文件路径: " import_file
  [[ -f "${import_file}" ]] || { err "文件不存在。"; return; }

  local backup
  backup="$(backup_rules)"

  local tmpdb
  tmpdb="$(make_txt_tmp)"
  cp -f "${XRAY_DB}" "${tmpdb}"

  local added=0 skipped=0 line_no=0
  while IFS= read -r raw || [[ -n "${raw}" ]]; do
    ((line_no+=1))
    local line
    line="$(echo "${raw}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -z "${line}" || "${line}" =~ ^# ]] && continue

    IFS='|' read -r f1 f2 f3 f4 f5 f6 extra <<< "${line}"

    local listen_host listen_port_input dest_host dest_port_input proto remark
    if [[ -n "${f6:-}" ]]; then
      listen_host="${f1}"
      listen_port_input="${f2}"
      dest_host="${f3}"
      dest_port_input="${f4}"
      proto="${f5}"
      remark="${f6}"
    else
      listen_host="0.0.0.0"
      listen_port_input="${f1}"
      dest_host="${f2}"
      dest_port_input="${f3}"
      proto="${f4}"
      remark="${f5:-}"
    fi

    if ! validate_port_or_range "${listen_port_input}" || ! validate_port_or_range "${dest_port_input}" || ! validate_proto "${proto}" || ! same_range_shape "${listen_port_input}" "${dest_port_input}"; then
      warn "第 ${line_no} 行格式无效，已跳过：${line}"
      ((skipped+=1))
      continue
    fi

    mapfile -t listen_ports < <(expand_ports "${listen_port_input}")
    mapfile -t dest_ports < <(expand_ports "${dest_port_input}")

    local i lp dp
    for i in "${!listen_ports[@]}"; do
      lp="${listen_ports[$i]}"
      dp="${dest_ports[$i]}"
      if grep -Fq "${listen_host}|${lp}|" "${tmpdb}"; then
        warn "第 ${line_no} 行规则已存在，已跳过端口：${listen_host}:${lp}"
        ((skipped+=1))
        continue
      fi
      echo "${listen_host}|${lp}|${dest_host}|${dp}|${proto}|${remark//|/_}" >> "${tmpdb}"
      ((added+=1))
    done
  done < "${import_file}"

  cp -f "${tmpdb}" "${XRAY_DB}"
  if ! rebuild_config; then
    warn "批量导入后配置测试失败，已回滚。"
    cp -f "${backup}" "${XRAY_DB}" 2>/dev/null || true
    rebuild_config || true
    rm -f "${tmpdb}"
    return 1
  fi

  systemctl restart xray || true
  rm -f "${tmpdb}"
  msg "批量导入完成：新增 ${added} 条，跳过 ${skipped} 条。备份：${backup}"
}

export_sample_batch_file() {
  local file="/root/xray-forward-sample.txt"
  cat > "${file}" <<'EOF'
# 格式1：listen_host|listen_port|dest_host|dest_port|proto|remark
0.0.0.0|9443|172.10.10.102|9443|tcp,udp|node1
0.0.0.0|28001-28010|172.10.10.102|28001-28010|tcp,udp|node-range
::|5353|2001:db8::10|5353|udp|dns6

# 格式2：listen_port|dest_host|dest_port|proto|remark
8443|1.2.3.4|443|tcp|web-forward
10000-10005|10.0.0.8|20000-20005|tcp|batch-map
EOF
  msg "样例文件已导出：${file}"
}

show_status() {
  echo
  echo -e "${BOLD}Xray 状态${RESET}"
  if service_exists; then
    systemctl is-enabled xray >/dev/null 2>&1 && echo "开机启动: 是" || echo "开机启动: 否"
    systemctl is-active xray >/dev/null 2>&1 && echo "运行状态: 运行中" || echo "运行状态: 未运行"
  else
    echo "服务状态: 未安装"
  fi

  if xray_installed; then
    echo -n "Xray 版本: "
    "${XRAY_BIN}" version 2>/dev/null | head -n 1 || echo "未知"
  else
    echo "Xray 版本: 未安装"
  fi

  echo "转发数量: $(count_forwards)"
  echo "配置文件: ${XRAY_MAIN_CONFIG}"
  [[ -f "${XRAY_MAIN_CONFIG}" ]] && ls -l "${XRAY_MAIN_CONFIG}"
  echo
}

restart_xray() {
  service_exists || { err "未检测到 xray.service，请先安装 Xray。"; return; }
  systemctl restart xray
  systemctl --no-pager --full status xray | sed -n '1,12p' || true
  msg "Xray 已重启。"
}

stop_xray() {
  service_exists || { err "未检测到 xray.service。"; return; }
  systemctl stop xray
  msg "Xray 已停止。"
}

start_xray() {
  service_exists || { err "未检测到 xray.service，请先安装 Xray。"; return; }
  systemctl start xray
  msg "Xray 已启动。"
}

enable_xray() {
  service_exists || { err "未检测到 xray.service，请先安装 Xray。"; return; }
  systemctl enable xray
  msg "已设置 Xray 开机启动。"
}

disable_xray() {
  service_exists || { err "未检测到 xray.service，请先安装 Xray。"; return; }
  systemctl disable xray
  msg "已取消 Xray 开机启动。"
}

validate_current_config() {
  ensure_deps
  if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool "${XRAY_MAIN_CONFIG}" >/dev/null || {
      err "当前 config.json JSON 语法错误。"
      return 1
    }
  fi
  if [[ -x "${XRAY_BIN}" ]]; then
    "${XRAY_BIN}" run -test -config "${XRAY_MAIN_CONFIG}"
  fi
}

check_port_occupancy() {
  read -r -p "请输入要检查的端口或端口段: " port_input
  validate_port_or_range "${port_input}" || { err "端口或端口段无效。"; return; }

  echo
  echo "TCP/UDP 监听占用情况："
  local found=0 p
  while read -r p; do
    if command -v ss >/dev/null 2>&1; then
      local out
      out="$(ss -lntup 2>/dev/null | grep -E "[:\]]${p}\b" || true)"
      if [[ -n "${out}" ]]; then
        echo "---- 端口 ${p} ----"
        echo "${out}"
        found=1
      fi
    fi
  done < <(expand_ports "${port_input}")

  (( found == 1 )) || echo "未发现明显占用"
}

verify_one_forward() {
  ensure_dirs
  [[ -s "${XRAY_DB}" ]] || { warn "当前没有任何转发规则。"; return; }

  list_forwards
  echo
  read -r -p "请输入要验证的序号: " idx
  [[ "${idx}" =~ ^[0-9]+$ ]] || { err "序号无效。"; return; }

  local line
  line="$(sed -n "${idx}p" "${XRAY_DB}")"
  [[ -n "${line}" ]] || { err "找不到该序号。"; return; }

  local listen_host listen_port dest_host dest_port proto remark
  IFS='|' read -r listen_host listen_port dest_host dest_port proto remark <<< "${line}"

  info "检查 Xray 是否监听 ${listen_host}:${listen_port} ..."
  if command -v ss >/dev/null 2>&1; then
    ss -lntup 2>/dev/null | grep -E "[:\]]${listen_port}\b" || warn "未发现端口 ${listen_port} 处于监听状态。"
  fi

  if [[ "${proto}" == "tcp" || "${proto}" == "tcp,udp" ]]; then
    echo
    info "尝试 TCP 连通性测试：${dest_host}:${dest_port}"
    if timeout 3 bash -c "exec 3<>/dev/tcp/${dest_host}/${dest_port}" 2>/dev/null; then
      msg "TCP 目标连通正常：${dest_host}:${dest_port}"
    else
      warn "TCP 目标连通测试失败：${dest_host}:${dest_port}"
    fi
  fi

  if [[ "${proto}" == "udp" || "${proto}" == "tcp,udp" ]]; then
    echo
    warn "UDP 无法像 TCP 一样做握手验证。这里只检查本机监听；需进一步验证请用 nc/socat 或实际业务流量测试。"
  fi
}

show_file_paths() {
  echo
  echo "脚本数据路径："
  echo "  配置文件 : ${XRAY_MAIN_CONFIG}"
  echo "  规则数据库: ${XRAY_DB}"
  echo "  规则目录 : ${XRAY_RULES_DIR}"
  echo
}

menu() {
  clear || true
  echo -e "${BOLD}Xray jq 版 TCP/UDP 转发管理脚本（支持端口段删除）${RESET}"
  echo "=================================================================="
  echo "1.  安装 Xray"
  echo "2.  更新 Xray"
  echo "3.  卸载 Xray"
  echo "------------------------------------------------------------------"
  echo "4.  增加单条/端口段转发（IPv4 / IPv6 / 域名）"
  echo "5.  删除单条转发（按序号）"
  echo "6.  删除端口/端口段转发（按监听地址+端口）"
  echo "7.  清空全部转发"
  echo "8.  批量导入转发"
  echo "9.  导出批量导入样例文件"
  echo "------------------------------------------------------------------"
  echo "10. 重启 Xray"
  echo "11. 停止 Xray"
  echo "12. 启动 Xray"
  echo "13. 设置开机启动 Xray"
  echo "14. 取消开机启动 Xray"
  echo "------------------------------------------------------------------"
  echo "15. 查看当前转发"
  echo "16. 查看状态"
  echo "17. 校验当前 config.json"
  echo "18. 检查端口占用"
  echo "19. 验证单条转发"
  echo "20. 显示文件路径"
  echo "0.  退出"
  echo "=================================================================="
}

main() {
  require_root
  check_systemd
  ensure_dirs

  while true; do
    menu
    read -r -p "请输入选项 [0-20]: " choice
    case "${choice}" in
      1) install_xray ;;
      2) update_xray ;;
      3) uninstall_xray ;;
      4) add_forward_interactive ;;
      5) delete_forward ;;
      6) delete_by_port_range ;;
      7) clear_forwards ;;
      8) batch_import_forwards ;;
      9) export_sample_batch_file ;;
      10) restart_xray ;;
      11) stop_xray ;;
      12) start_xray ;;
      13) enable_xray ;;
      14) disable_xray ;;
      15) list_forwards ;;
      16) show_status ;;
      17) validate_current_config ;;
      18) check_port_occupancy ;;
      19) verify_one_forward ;;
      20) show_file_paths ;;
      0) exit 0 ;;
      *) err "无效选项，请重新输入。" ;;
    esac
    echo
    read -r -p "按回车继续..." _
  done
}

main "$@"
