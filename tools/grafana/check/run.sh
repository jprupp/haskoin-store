#!/bin/sh
# Check the Grafana dashboard against a real Telegraf and a real InfluxDB,
# with a known load:
#
#   tools/grafana/check/run.sh
#
# It generates the dashboard, starts InfluxDB 1.8, Telegraf with the statsd
# input of telegraf.conf, and Grafana with the dashboard, in a pod of
# Podman. Then it sends a known load for two minutes and a half as a store
# sends it (Sender.hs): with the StatsD configuration of app/Main.hs, read
# there, and the store's own code for the metrics that it exports. After a
# hundred seconds it runs every query of the dashboard through Grafana,
# holds some to what was sent, and checks that the dashboard reads every
# measurement that Telegraf wrote (check.py). It ends with a failure if a
# query fails or a figure is wrong, and removes the pod either way.
#
# With `keep` as its argument it leaves the pod running afterwards, with the
# sender, so that the dashboard can be looked at in a browser, at the address
# that it prints: what a panel does after its queries, naming the series and
# adding them up, is only seen there.
#
# With `listen` as its argument it sends nothing, and leaves the pod
# running for a store of one's own: start one with
# `--statsd-host 127.0.0.1 --statsd-port CHECK_STATSD_PORT`, then run
# check.py as this script prints.
#
# It needs podman, python3, and stack with the store built (haskell-dev --stack
# build): the sender is compiled against it. Telegraf listens on
# 127.0.0.1:CHECK_STATSD_PORT (18125) and Grafana on
# 127.0.0.1:CHECK_GRAFANA_PORT (13000).
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
pod=haskoin-grafana-check
statsd=${CHECK_STATSD_PORT:-18125}
grafana=${CHECK_GRAFANA_PORT:-13000}
mode=${1:-}
work=$(mktemp -d)
sender=

cleanup() {
  status=$?
  if [ "$mode" = keep ] && [ "$status" -eq 0 ]; then
    echo "Left running: http://127.0.0.1:$grafana/d/haskoin-store"
    echo "The sender goes on for an hour. Stop both with:"
    echo "  kill $sender; podman pod rm -f $pod; rm -r $work"
  elif [ "$mode" = listen ] && [ "$status" -eq 0 ]; then
    echo "Listening for StatsD on 127.0.0.1:$statsd; Grafana on http://127.0.0.1:$grafana/d/haskoin-store"
    echo "Check every query with:"
    echo "  python3 $here/check.py --store $work/dashboards/haskoin-store.json http://127.0.0.1:$grafana"
    echo "Remove the pod with: podman pod rm -f $pod; rm -r $work"
  else
    [ -n "$sender" ] && kill "$sender" 2> /dev/null || true
    podman pod rm -f "$pod" > /dev/null 2>&1 || true
  fi
  # a pod left running reads the dashboard from it
  [ "$mode" = keep ] || [ "$mode" = listen ] || rm -rf "$work"
}
trap cleanup EXIT

# One constant of app/Main.hs, as its line `name = value` has it.
constant() {
  value=$(sed -n "s/^$1 = \"*\([^\"]*\)\"*\$/\1/p" "$root/app/Main.hs")
  [ -n "$value" ] || { echo "No constant $1 in app/Main.hs" >&2; exit 1; }
  echo "$value"
}
prefix=$(constant statsdPrefix)
samples=$(constant statsdSamples)
aggregates=$(constant statsdAggregates)

# The settings are copied, so that the labels that Podman gives what a
# container reads are not put on files of the repository.
mkdir -p "$work/provisioning/datasources" "$work/provisioning/dashboards" "$work/dashboards"
cp "$here/telegraf.conf" "$work/telegraf.conf"
cp "$here/grafana/datasources.yaml" "$work/provisioning/datasources/"
cp "$here/grafana/dashboards.yaml" "$work/provisioning/dashboards/"
python3 "$root/tools/grafana/haskoin_grafana.py" "$work/dashboards/haskoin-store.json" > /dev/null

if [ "$mode" != listen ]; then
  echo "Compiling the sender"
  mkdir -p "$work/sender"
  (cd "$root" && stack ghc --package haskoin-store --package statsd-rupp -- \
    -O0 -threaded -rtsopts '-with-rtsopts=-T' -outputdir "$work/sender" -o "$work/sender/sender" \
    "$here/Sender.hs") > "$work/compile.log" 2>&1 || { cat "$work/compile.log"; exit 1; }
fi

podman pod rm -f "$pod" > /dev/null 2>&1 || true
podman pod create --name "$pod" \
  -p "127.0.0.1:$statsd:8125/udp" \
  -p "127.0.0.1:$grafana:3000" > /dev/null
podman run -d --pod "$pod" --memory 1g docker.io/library/influxdb:1.8 > /dev/null
# Telegraf's image starts it through a program that Podman without root
# does not let it run: start Telegraf itself.
podman run -d --pod "$pod" --memory 512m --entrypoint telegraf \
  -v "$work/telegraf.conf:/etc/telegraf/telegraf.conf:ro,Z" \
  docker.io/library/telegraf:1.33 --config /etc/telegraf/telegraf.conf > /dev/null
podman run -d --pod "$pod" --memory 1g \
  -e GF_AUTH_ANONYMOUS_ENABLED=true \
  -e GF_AUTH_ANONYMOUS_ORG_ROLE=Admin \
  -v "$work/provisioning:/etc/grafana/provisioning:ro,Z" \
  -v "$work/dashboards:/var/lib/grafana/dashboards:ro,Z" \
  docker.io/grafana/grafana:11.4.0 > /dev/null

echo "Waiting for Grafana"
tries=0
until python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$grafana/api/health', timeout=2)" \
  2> /dev/null; do
  tries=$((tries + 1))
  [ "$tries" -lt 60 ] || { echo "Grafana did not start"; exit 1; }
  sleep 2
done

[ "$mode" = listen ] && exit 0

seconds=150
[ "$mode" = keep ] && seconds=3600
echo "Sending for $seconds seconds as a store does: prefix $prefix, samples $samples, aggregates $aggregates"
"$work/sender/sender" "$statsd" "$seconds" "$prefix" "$samples" "$aggregates" > "$work/sender.log" 2>&1 &
sender=$!
# Telegraf's intervals of ten seconds: enough of them for the middle of the
# range to be whole ones
sleep 100
kill -0 "$sender" 2> /dev/null || { cat "$work/sender.log"; echo "The sender stopped"; exit 1; }

python3 "$here/check.py" "$work/dashboards/haskoin-store.json" "http://127.0.0.1:$grafana"
