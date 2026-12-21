# shellcheck shell=bash
# The key is made by hand, once, with a passphrase; it stays in the home volume.
key=$HOME/.ssh/id_ed25519
if [ -f "$key" ]; then
  echo "there is a key already:"
  cat "$key.pub"
  exit 0
fi

(umask 077; mkdir -p "$HOME/.ssh")
until ssh-keygen -q -t ed25519 -C "jumpbox $(date +%F)" -f "$key" &&
  ! ssh-keygen -y -P "" -f "$key" >/dev/null 2>&1; do
  echo "A passphrase is required."
  rm -f "$key" "$key.pub"
done
echo "Allow this on each machine:"
cat "$key.pub"
