{
\unset -f builtin
\builtin printf 'FXSNAP:@NONCE@:ENV\0'
/usr/bin/env -0
\builtin printf 'FXSNAP:@NONCE@:NAMES\0'
\builtin printf '%s\0' $(\builtin compgen -a) $(\builtin compgen -A function)
\builtin printf 'FXSNAP:@NONCE@:REPLAY\0'
for __fx_snapshot_name in extglob nullglob dotglob globstar nocaseglob failglob nocasematch globasciiranges; do
  \builtin shopt -p "$__fx_snapshot_name" 2>/dev/null
done
\builtin trap - DEBUG
\builtin shopt -s extdebug
__fx_snapshot_sources=$(\builtin declare -F $(\builtin compgen -A function))
\builtin shopt -u extdebug
while \builtin read -r __fx_snapshot_name __fx_snapshot_line __fx_snapshot_file; do
  case $__fx_snapshot_name in __fx_snapshot_*|'') continue;; esac
  case $__fx_snapshot_name in _*) case $__fx_snapshot_file in *completion*) continue;; esac;; esac
  \builtin declare -f -- "$__fx_snapshot_name"
done <<< "$__fx_snapshot_sources"
\builtin alias -p
\builtin printf '\0FXSNAP:@NONCE@:END\0'
} 2>/dev/null