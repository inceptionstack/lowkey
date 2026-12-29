# Rules for GNU sed -E (LC_ALL=C) that mask secrets in the setup log, on the
# machine, before any of it leaves: people with read access to the account can
# read the SSM parameter and the output of a Run Command.
# Used by publish_setup_log in deploy/bootstrap.sh and by box_log_command in
# install.sh, which puts this file between single quotes: write \x27 for one.
# Both check for the last line, so that half a file is not used.
# Patterns cannot know every secret. Do not print one in the first place.

# No colors and no control characters: they can split a secret.
s/\x1b\][^\x07\x1b]*(\x07|\x1b\\)?//g
s/\x1b\[[0-?]*[ -.\/]*[@-~]//g
s/\x1b[ -.\/]+[0-~]//g
s/\r/ /g
s/[\x00-\x08\x0b-\x1f\x7f]//g

# A private key: on one line, or up to its end. A line of our own log also ends
# it, so that a key without an end does not hide why setup failed.
s/-----BEGIN[^-]*PRIVATE KEY[^-]*-----.*-----END[^-]*-----/***/g
/-----BEGIN[^-]*PRIVATE KEY/,/-----END|^\[[A-Z]/{
  /^\[[A-Z]/!s/.*/***/
}

# The value of a name on an earlier line. The hold space says what is open:
# L a list, B a YAML block (then its indent), D a YAML list, Q "name": then
# "value":, or the next item of a list, N the next line with text.
G
/\nL$/{
  /^\[[A-Z]|^[A-Za-z]/!{
    /^[[:space:]]*\]|\][] ,;})]*\n/{
      x
      s/.*//
      x
    }
    s/.*/***/
    b
  }
}
/\nB[[:space:]]*$/{
  /^([[:space:]]*)[[:space:]]+[^[:space:]][^\n]*\nB\1$/{
    s/.*/***/
    b
  }
}
/^[[:space:]]*-[[:space:]][^\n]*\nD$/{
  s/.*/***/
  b
}
/\nQ$/{
  /^[[:space:]]*["\x27]?(parameter)?value["\x27]?[[:space:]]*:|^[[:space:]]*b?["\x27][^"\x27]*["\x27][] ,)}]*\n/I{
    s/.*/***/
    x
    s/.*//
    x
    b
  }
}
/\nN$/{
  /^[[:space:]]*\[[[:space:]]*\n/{
    x
    s/.*/L/
    x
    s/.*/***/
    b
  }
  /^[[:space:]]*\n|:[[:space:]]*\n|^[[:space:]]*(\[[A-Z]|✗|✓|→|⚠|=====|curl:)|\b([a-z]*(error|exception)|fail(ed|ure|s)?|fatal|denied|(un)?authorized|forbidden|invalid|cannot|could not|unable|not found|no (such|space|match)|timed? ?out|refused|missing|required|killed|exceeded|HTTP [45][0-9]+)\b/I!{
    x
    s/.*//
    x
    /^[[:space:]]*-[[:space:]]/{
      x
      s/.*/D/
      x
    }
    s/.*/***/
    b
  }
}
# A blank line, and in a "name": "value": pair any other line, closes nothing.
/^[[:space:]]*\n|^[[:space:]]*["\x27]?[A-Za-z]+["\x27]?:.*\nQ$/!{
  x
  s/.*//
  x
}
s/\n[^\n]*$//

# Note in the hold space, on a line of its own, that this line may have a login:
# the rules below can hide the "@" of user:password@host. Used by the last rule.
/:[^[:space:]"\x27\x2f]*@/{
  x
  s/$/\n@/
  x
}

s/^[[:space:]]*[A-Za-z0-9+\/]{40,}=*[[:space:]]*$/***/

# Links: user:password@host, then all after "?", then "#name=value".
# \x01 breaks a match: after a port, and in npm:package@version.
s/(:\/\/[^\/[:space:]"\x27@:]+:[0-9]{1,5})\//\1\x01\//g
s/\bnpm:/npm\x01:/g
s/(:(\\?\/){2})[^\/[:space:]"\x27@]*:[^[:space:]"\x27\x01]*@/\1***@/g
s/(:(\\?\/){2})[^\/[:space:]"\x27]*@/\1***@/g
s/(:(\\?\/){2}[^[:space:]"\x27<>?#]*\?)[^[:space:]"\x27<>]+/\1***/g
s/(:(\\?\/){2}[^[:space:]"\x27<>#]*#)[^[:space:]"\x27<>]*(=|%3D)[^[:space:]"\x27<>]*/\1***/Ig
s/((hooks\.slack\.com\/services|discord(app)?\.com\/api\/webhooks)\/)[^[:space:]"\x27]+/\1***/g
s/((^|[^A-Za-z])sig(nature)?(=|%3D))[^[:space:]"&]+/\1***/Ig

# Secrets by shape.
s/(bearer([[:space:]:=]|%20)+)[^[:space:]"\x27]+/\1***/Ig
s/(basic[[:space:]]+)[A-Za-z0-9+\/]{6,}=+/\1***/Ig
s/(^|[^A-Za-z0-9])(ksk_|gh[a-z]_|github_pat_|gl[a-z]{2,5}-|xox[a-z]-|xapp-|[rs]k_(live|test)_|whsec_|tskey-|sk-|AIza|ABSK|bedrock-api-key-)[A-Za-z0-9_+\/=-]{6,}/\1***/g
s/(^|[^A-Za-z0-9])(hf_|npm_|dckr_pat_|gsk_|xai-|pypi-|ya29\.|SG\.|AGE-SECRET-KEY-)[A-Za-z0-9._-]*[A-Za-z0-9]{16,}[A-Za-z0-9._-]*/\1***/g
s/(AKIA|ASIA)[0-9A-Z]{16}/***/g
s/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]*)*/***/g
s/[0-9]{6,}(:|%3A)[A-Za-z0-9_-]{25,}/***/Ig
s/(^|[^A-Za-z0-9])[0-9a-fA-F]{32,}($|[^A-Za-z0-9])/\1***\2/g
s/(^|[^A-Za-z0-9+\/])[A-Za-z0-9+\/]{40}($|[^A-Za-z0-9+\/])/\1***\2/g
s/[A-Za-z0-9+]{41,}=*|[A-Za-z0-9+\/]{100,}=*/***/g

# Secrets by name. \x02 marks a name that has a secret behind it. The mark comes
# off when a message follows, and off names that are part of an error.
s/(api|access|private|signing|encryption|account|master|shared)[ _-]*key|[_-]key|token|secret|passw|passphrase|[_-]pwd|credential|cookie|authorization|session[_-]?(id|key)|[_-]auth/&\x02/Ig
s/([_-]pass|"auth)([^A-Za-z\x02]|$)/\1\x02\2/Ig
s/(secret)\x02(smanager)/\1\2/Ig
s/(arn:[^[:space:]]*:secret)\x02:/\1:/g
s/(max[A-Za-z_]*token)\x02(s)/\1\2/Ig
s/(unexpected token)\x02/\1/Ig
s/(secret)\x02([[:space:]]+[A-Za-z0-9_.\/-]+ (was |is )?(not found|does not exist))/\1\2/Ig
s/(Exception|Error|Providers|ClientTokenId):/\1\x01:/g
s/\x02([A-Za-z0-9_-]*:[[:space:]]+([a-z]+(exception|error|failure)|(access|permission) ?denied|no (such|space|valid)|(command )?not (found|authorized)|connect(ion)?|timed? ?out|unable|cannot|could not|failed|invalid|expected|must|missing|required|unauthorized|forbidden|curl|killed|authentication token\x02? manipulation|read-only|is a directory)\b)/\1/Ig

# A name at the end of a line: remember what is open for the next one.
/\x02[A-Za-z0-9_\x02-]*[\\"\x27]*[[:space:]]*[:=][[:space:]]*[[(][[:space:]]*$/{
  x
  s/[^\n]*/L/
  x
}
/\x02[A-Za-z0-9_\x02-]*["\x27]?[[:space:]]*:[[:space:]]*[|>][-+0-9]*[[:space:]]*$/{
  x
  G
  s/^[^\n]*(\n@)?\n([[:space:]]*).*/B\2\1/
  x
}
/\x02[A-Za-z0-9_\x02-]*["\x27],?[[:space:]]*$|name["\x27]?:[[:space:]]*[^[:space:]]*\x02[A-Za-z0-9_\x02-]*["\x27]?,?[[:space:]]*$/I{
  x
  s/[^\n]*/Q/
  x
}
/\x02[A-Za-z0-9_\x02-]*[\\"\x27]*[[:space:]]*:[[:space:]]*["\x27]?[[:space:]]*$|--[A-Za-z0-9\x02-]*\x02[A-Za-z-]*[[:space:]=]+\\$/{
  x
  s/[^\n]*/N/
  x
}

# The rest of the line: headers and passwords. To the quote around it, if any.
s/(authorization\x02[[:space:]]*[:=][[:space:]]*)[^"\x27[:space:]][^"\x27]*("[^"]*"[^"\x27]*)*/\1***/Ig
s/(cookie\x02[0-9]*:[[:space:]]+)[^"\x27[:space:]][^"\x27]*/\1***/Ig
s/(\x27[A-Za-z0-9_\x02-]*\x02[A-Za-z0-9_\x02-]*[:=])[^\x27]+/\1***/g
s/("[A-Za-z0-9_\x02-]*\x02[A-Za-z0-9_\x02-]*[:=])[^"]+/\1***/g
s/(pass(w|phrase)\x02[A-Za-z0-9_\x02-]*[[:space:]]*:[[:space:]]+)[^"\x27[:space:]].*/\1***/Ig
# "name": "TOKEN", "value": "...". <Token>...</Token>. A list on one line.
s/(\x02[A-Za-z0-9_\x02-]*\\*",[^{}]*"(parameter)?value\\*"[[:space:]]*:[[:space:]]*\\*")[^"\\]*/\1***/Ig
s/(<[A-Za-z0-9_:\x02-]*\x02[A-Za-z0-9_\x02-]*>)[^<]+/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*[\\"\x27]+[[:space:]]*:[[:space:]]*\[)[^]]+/\1***/g
# "name": "value" in JSON inside JSON, then in JSON, Python, Node, Rust, Ruby;
# then "name", "value" in a list.
s/(\x02[A-Za-z0-9_\x02-]*\\"[[:space:]]*:[[:space:]]*\\")([^"\\]|\\+[^"\\]|\\\\\\")*/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*\\\\+"[[:space:]]*:[[:space:]]*\\\\+")([^"\\]|\\+[^"\\])*/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*["\x27]?[[:space:]]*(=>|[:=]+)[[:space:]]*([A-Za-z]+\(|b)?")([^"\\]|\\.)*/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*["\x27]?[[:space:]]*(=>|[:=]+)[[:space:]]*([A-Za-z]+\(|b)?\x27)([^\x27\\]|\\.)*/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*\x27,[^{}]*\bvalue\x27?:[[:space:]]*\x27)[^\x27]*/\1***/Ig
s/(\x02[A-Za-z0-9_\x02-]*\\*["\x27],[[:space:]]*b?\\*")([^"\\]|\\[^"])*(\\*"[[:space:]]*([],})]|$))/\1***\3/g
s/(\x02[A-Za-z0-9_\x02-]*["\x27],[[:space:]]*b?\x27)([^\x27\\]|\\.)*(\x27[[:space:]]*([],})]|$))/\1***\3/g
s/(pass(w|phrase)?\x02[A-Za-z0-9_\x02-]*["\x27][[:space:]]*:[[:space:]]*)[0-9]+/\1***/Ig
# name=value, name: value, name => value. Then --name value.
s/(\x02[A-Za-z0-9_\x02-]*( provided| supplied| given)?[[:space:]]*([:=]+>?|%3D|->)[[:space:]]*)("[^"]*"|\$?\x27[^\x27]*\x27(\\\x27\x27[^\x27]*\x27)*|["\x27]?[^[:space:]"\x27][^[:space:]"]*)/\1***/Ig
s/((^|[[:space:]"\x27])--([A-Za-z0-9\x02-]*\x02(ord|s|-string|-value)?|pass|value)[[:space:]=]+)("[^"]*"|\x27[^\x27]*\x27|[^-\\[:space:]][^[:space:]]*|-[^-[:space:]][^[:space:]]{5,})/\1***/g
s/((^|[[:space:]])(-u|--user)[[:space:]=]*)[^[:space:]:]+:[^[:space:]]+/\1***/g
s/((\blogin\b.*|sshpass)[[:space:]]-p[[:space:]]*)[^[:space:]]+/\1***/g
s/(\bmysql[a-z]*[[:space:]](.*[[:space:]])?-p)[^[:space:]]+/\1***/g
# No sign between name and value: only a value with a digit in it.
s/((\x02[A-Za-z0-9_\x02-]*|(^|[^A-Za-z])key)([[:space:]]+(is|was))?[[:space:]]+["\x27]?)([A-Za-z_+=.~-]*[0-9][A-Za-z0-9_+\/=.~-]{7,}|[A-Za-z0-9_+=.~-]{7,}[0-9][A-Za-z0-9_+\/=.~-]*)/\1***/Ig
s/((^|[^A-Za-z])key["\x27]?[[:space:]]*[:=][[:space:]]*["\x27]?)[A-Za-z0-9_+\/=-]{16,}/\1***/Ig

# user:password@host with no scheme. After the names: in "Error:password=a@b" the
# password is not "password=a". \x2f is "/": in [] a "\/" would shut out "\" as well.
s/(Exception|Error|Providers|ClientTokenId)\x01:/\1:/g
s/(^|[[:space:]"\x27(=])[^[:space:]"\x27(=:\x2f@\x01]+:[^[:space:]"\x27\x2f@]+@([A-Za-z]|([0-9]+\.){3}[0-9])/\1***@\2/g

s/[\x01\x02]//g

# With a word like "token=" in the password, the rules above hid only its end: hide
# the start too. Last, and it only takes text away, so no other rule can miss a name.
x
/\n@$/{
  s/\n@$//
  x
  s/((^|[[:space:]"\x27(=])([^[:space:]"\x27(=:\x2f@]+:|\*\*\*@))[^[:space:]"\x27\x2f]*\*\*\*/\1***/g
  x
}
x
# end of rules
