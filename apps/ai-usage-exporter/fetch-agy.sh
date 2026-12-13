#!/bin/sh
set -eu

# Pin the official archive and verify it before extracting any executable.
release=1.5.25-4542227695927296
case "$(uname -m)" in
  x86_64)
    archive=linux-x64/cli_linux_x64.tar.gz
    sha512=b14aeb6be86ba4111ed327e18c6b7b624bb17d34dbf9d72b9e3abb77af7caf1108a45fe6f480764f1e95adeb684bc4112642bc0ce4d5a7637a6eef74edf85e0a
    ;;
  aarch64)
    archive=linux-arm/cli_linux_arm64.tar.gz
    sha512=dc0b974affde9623b159eec34d72fd48f0d220538a7fa60c68ff78615e65b732a3e02069f0c46c3c7d25493a19f9a6da6fe60dd71d35dc3eb1dc5718b747d446
    ;;
  *) echo "Unsupported Antigravity architecture" >&2; exit 1 ;;
esac

curl -fsS --retry 2 --max-time 120 -o cli.tar.gz \
  "https://storage.googleapis.com/antigravity-public/antigravity-cli/$release/$archive"
printf '%s  cli.tar.gz\n' "$sha512" | sha512sum -c -
tar -xzf cli.tar.gz antigravity
chmod 0555 antigravity
mv antigravity agy
rm cli.tar.gz
