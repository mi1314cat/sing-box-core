#!/bin/bash
# 生成仓库根目录的 VERSION —— src/ 全部文件的内容哈希 (前 12 位)。
# 提交前跑一次: bash tools/gen_version.sh && git add VERSION
# 为什么是内容哈希而不是提交号: 只改 README 不该让所有用户"有更新"。
set -u
cd "$(dirname "$0")/.." || exit 1
v=$(find src -type f ! -name '*.pyc' ! -path '*/__pycache__/*' -print0 \
      | sort -z | xargs -0 cat | sha1sum | cut -c1-12)
printf '%s\n' "$v" > VERSION
echo "VERSION -> $v"
