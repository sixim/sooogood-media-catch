#!/bin/zsh
# Renders every poster in posters.html to out/ (needs Google Chrome).
set -euo pipefail
cd "${0:A:h}"
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
mkdir -p out
render() { # page lang width height scale name
  "$chrome" --headless=new --disable-gpu --hide-scrollbars --allow-file-access-from-files \
    --force-device-scale-factor=$5 --window-size=$3,$4 --virtual-time-budget=4000 \
    --screenshot="$PWD/out/$6.png" "file://$PWD/posters.html?p=$1&l=$2" >/dev/null 2>&1
}
for l in zh en; do
  i=1
  for p in cover cloud engine auto privacy; do
    render $p $l 1080 1440 2 "$l-0$i-$p-1080x1440@2x"; i=$((i+1))
  done
  render wide $l 1600 900 2 "$l-wide-1600x900@2x"
  render social $l 1280 640 1 "$l-github-social-1280x640"
done
ls out
