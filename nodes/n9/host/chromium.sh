# shellcheck shell=bash
args=()
for arg do
  case $arg in
    --no-sandbox|--disable-setuid-sandbox) ;;
    *) args+=("$arg") ;;
  esac
done
exec @chromium@ "${args[@]}"
