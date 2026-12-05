{
\builtin zmodload zsh/parameter 2>/dev/null
\builtin printf 'FXSNAP:@NONCE@:ENV\0'
/usr/bin/env -0
\builtin printf 'FXSNAP:@NONCE@:NAMES\0'
\builtin printf '%s\0' ${(k)aliases} ${(k)galiases} ${(k)saliases} ${(k)functions}
\builtin printf 'FXSNAP:@NONCE@:REPLAY\0'
\builtin print -r -- '\builtin unalias -a; \builtin unalias -as'
\builtin typeset -p fpath
for __fx_snapshot_name in ${(ko)functions}; do
  case $__fx_snapshot_name in (prompt_*|__fx_snapshot_*) continue;; esac
  if [[ $__fx_snapshot_name == _* ]]; then
    __fx_snapshot_file=${functions_source[$__fx_snapshot_name]-}
    if [[ -z $__fx_snapshot_file || ${__fx_snapshot_file:t} == "$__fx_snapshot_name" ]]; then continue; fi
  fi
  \builtin functions -- $__fx_snapshot_name
done
\builtin alias -L
\builtin alias -sL
for __fx_snapshot_name in extendedglob globdots nullglob nomatch kshglob shglob globstarshort bareglobqual caseglob numericglobsort rcexpandparam shwordsplit ksharrays magicequalsubst braceccl rcquotes shortloops cshnullglob globsubst; do
  if [[ -o $__fx_snapshot_name ]]; then
    \builtin print -r -- "\\builtin setopt $__fx_snapshot_name"
  else
    \builtin print -r -- "\\builtin unsetopt $__fx_snapshot_name"
  fi
done
\builtin printf '\0FXSNAP:@NONCE@:END\0'
} 2>/dev/null