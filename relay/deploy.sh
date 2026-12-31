#!/bin/sh
# Deploys the relay with cf, Cloudflare's command line tool (npx fetches it). Sign in once: npx cf auth login
# worker.js is one plain module, so nothing is built: this lays out cf's Build Output by hand and uploads it.
# worker.config.json holds the settings. Its log settings keep only what worker.js itself logs, Apple's refusals:
# a log of every push would fill up with the phone's token. Usage: sh relay/deploy.sh [--dry-run]
set -e
cd "$(dirname "$0")"
out=.cloudflare/output/v1
rm -rf .cloudflare; mkdir -p $out/workers/default/bundle
echo '{"producer":{"name":"tinymail","version":"1"},"buildContext":{"isPreview":false}}' > $out/config.json
cp worker.config.json $out/workers/default/
cp worker.js $out/workers/default/bundle/
npx -y cf@1 deploy --prebuilt "$@"
