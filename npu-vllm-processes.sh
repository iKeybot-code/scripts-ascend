#!/usr/bin/env bash
set -euo pipefail

if ! info=$(LC_ALL=C npu-smi info 2>&1); then
    printf 'npu-smi 查询失败：%s\n' "$info" >&2
    exit 1
fi
if [[ "$info" != *"Process id"* ]]; then
    printf '未找到 npu-smi 进程表，请检查当前驱动输出。\n' >&2
    exit 1
fi

mapfile -t rows < <(printf '%s\n' "$info" | awk -F '|' '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    /^[|]/ && $2 ~ /^[[:space:]]*Chip[[:space:]]+Phy-ID[[:space:]]*$/ && $4 ~ /AICore\(%\)/ {
        chip_table = 1
        next
    }
    $3 ~ /^[[:space:]]*Process id[[:space:]]*$/ { table = 1; next }
    chip_table && !table && NF >= 5 {
        split(trim($2), ids, /[[:space:]]+/)
        bus = trim($3)
        if (ids[1] ~ /^[0-9]+$/ && ids[2] ~ /^[[:digit:]]*[[:alpha:]]/) {
            card = ids[1]
        } else if (card != "" && ids[1] ~ /^[0-9]+$/ && ids[2] ~ /^[0-9]+$/ && bus ~ /:[0-9a-fA-F]+:/) {
            split(trim($4), counters, /[[:space:]]+/)
            value = counters[1]
            sub(/%$/, "", value)
            if (value ~ /^[0-9]+(\.[0-9]+)?$/ && value + 0 <= 100) {
                core[card, ids[1]] = value "%"
            }
        }
    }
    table && NF >= 5 {
        chip = trim($2)
        pid = trim($3)
        if (chip ~ /^[0-9]+([[:space:]]+[0-9]+)?$/ && pid ~ /^[0-9]+$/ && pid > 0) {
            count = split(chip, parts, /[[:space:]]+/)
            chip_id = (count == 2 ? parts[2] : "N/A")
            key = parts[1] SUBSEP chip_id
            print parts[1] "\t" chip_id "\t" pid "\t" trim($4) "\t" trim($5) "\t" (key in core ? core[key] : "N/A")
        }
    }
')
if (( ${#rows[@]} == 0 )); then
    printf '未检测到正在运行的 NPU 进程。\n'
    exit 0
fi

declare -A container_name=() container_dir=() matched_pids=() npu_aicore=()
count=0
unreadable=0
headers=(NPU CHIP PID ELAPSED CONTAINER CWD_OR_CONFIG MEM_MB AICORE ProcessName)
cells=("${headers[@]}")
for row in "${rows[@]}"; do
    IFS=$'\t' read -r npu chip pid reported_name memory aicore <<< "$row"
    details=$(ps -ww -p "$pid" -o etime=,comm=,args= 2>/dev/null || true)
    read -r elapsed comm args <<< "$details"
    names="${reported_name,,} ${comm,,} ${args,,}"
    [[ "$names" == *vllm* ]] || continue
    if [[ "$chip" == N/A ]]; then
        if [[ ! ${npu_aicore[$npu]+present} ]]; then
            if usage=$(LC_ALL=C npu-smi info -t usages -i "$npu" 2>/dev/null); then
                rate=$(awk -F: '
                    $1 ~ /^[[:space:]]*Aicore Usage Rate\(%\)[[:space:]]*$/ {
                        gsub(/[[:space:]]/, "", $2)
                        if ($2 ~ /^[0-9]+(\.[0-9]+)?$/ && $2 + 0 <= 100) {
                            print $2 "%"
                        }
                        exit
                    }
                ' <<< "$usage")
            else
                rate=''
            fi
            npu_aicore[$npu]=${rate:-N/A}
        fi
        aicore=${npu_aicore[$npu]}
    fi
    name='host'
    config_dir=''
    if [[ -r "/proc/$pid/cgroup" ]]; then
        cgroup=$(<"/proc/$pid/cgroup") || cgroup=''
        if [[ "$cgroup" =~ docker[-/]([0-9a-f]{12,64})(\.scope|/|$) ]]; then
            cid=${BASH_REMATCH[1]}
            if [[ ! ${container_name[$cid]+present} ]]; then
                name_info=$(docker inspect --type container --format '{{.Name}}|{{.Config.WorkingDir}}' "$cid" 2>/dev/null || true)
                if [[ "$name_info" == */*'|'* ]]; then
                    container_name[$cid]=${name_info%%|*}
                    container_dir[$cid]=${name_info#*|}
                else
                    container_name[$cid]=${cid:0:12}
                    container_dir[$cid]=''
                fi
            fi
            name=${container_name[$cid]#/}
            config_dir=${container_dir[$cid]}
        fi
    elif [[ ! -d "/proc/$pid" ]]; then
        name='已退出'
    else
        name='未知'
    fi
    if ! cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null); then
        unreadable=$((unreadable + 1))
        cwd='不可读'
        [[ -z "$config_dir" ]] || cwd="$config_dir [容器配置]"
    fi
    cells+=("$npu" "$chip" "$pid" "${elapsed:--}" "$name" "$cwd" "$memory" "$aicore" "${reported_name:-$comm}")
    count=$((count + 1))
    matched_pids[$pid]=1
done
column_count=${#headers[@]}
widths=()
display_widths=()
for ((i = 0; i < ${#cells[@]}; i++)); do
    column=$((i % column_count))
    cell=${cells[i]}
    width=$(printf '%s\n' "$cell" | wc -L)
    display_widths[i]=$width
    if (( width > ${widths[column]:-0} )); then
        widths[column]=$width
    fi
done
for ((i = 0; i < ${#cells[@]}; i++)); do
    column=$((i % column_count))
    if (( column == column_count - 1 )); then
        printf '%s\n' "${cells[i]}"
    else
        printf '%s%*s' "${cells[i]}" "$((widths[column] - display_widths[i] + 2))" ''
    fi
done
if (( count == 0 )); then
    printf 'NPU 进程表有 %d 条记录，未匹配到 vLLM。\n' "${#rows[@]}"
else
    printf '汇总：NPU 进程表 %d 条，匹配 vLLM %d 条、%d 个唯一 PID，实际工作目录不可读 %d 条。\n' \
        "${#rows[@]}" "$count" "${#matched_pids[@]}" "$unreadable"
fi
