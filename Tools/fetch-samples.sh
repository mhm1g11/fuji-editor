#!/bin/bash
# Downloads three public X-E5 files into Samples/ (CC0, from raw.pixls.us) and checks them.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Samples
while read -r id sha name url; do
  file="Samples/$name.RAF"
  if [ -f "$file" ] && echo "$sha  $file" | shasum -a 256 -c - >/dev/null 2>&1; then continue; fi
  echo "Fetching $name"
  curl -fsSL --retry 3 --max-time 900 -o "$file" "https://raw.pixls.us/getfile.php/$id/nice/$url"
  echo "$sha  $file" | shasum -a 256 -c -
done <<'LIST'
8507 7595cf39268d2b026773fe5648f0d96c93a3781d0c73c90604e16866ae9fbf0e uncompressed Fujifilm%20-%20X-E5%20-%2014bit%20uncompressed%20%283%3A2%29.RAF
8508 ff94e2e0d90ba29cacfacceab150a666e329945bd9e281cfced9564d06fc4070 lossless Fujifilm%20-%20X-E5%20-%2014bit%20lossless%20compressed%20%283%3A2%29.RAF
8509 28f56cc9784164209e92fae209bdcc78267bd692aa2fb964595485f7e93692ab lossy Fujifilm%20-%20X-E5%20-%2014bit%20lossy%20compressed%20%283%3A2%29.RAF
LIST
