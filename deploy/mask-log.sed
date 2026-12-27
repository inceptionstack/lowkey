# Rules for GNU sed -E (LC_ALL=C) that mask secrets in the setup log, on the
# machine, before any of it leaves: people with read access to the account can
# read the SSM parameter and the output of a Run Command.
# Used by publish_setup_log in deploy/bootstrap.sh and by box_log_command in
# install.sh, which puts this file between single quotes: write \x27 for one.
# Patterns cannot know every secret. Do not print one in the first place.

# No colors and no control characters: they can split a secret.
s/\x1b\[[0-?]*[ -\/]*[@-~]//g
s/\r/ /g
s/[\x01-\x08\x0b-\x1f\x7f]//g

# A private key: on one line, or up to its end. A line of our own log also ends
# it, so that a key without an end does not hide why setup failed.
s/-----BEGIN[^-]*PRIVATE KEY[^-]*-----.*-----END[^-]*-----/***/g
/-----BEGIN[^-]*PRIVATE KEY/,/-----END|^\[[A-Z]/{
  /^\[[A-Z]/!s/.*/***/
}
s/^[[:space:]]*[A-Za-z0-9+\/]{40,}=*[[:space:]]*$/***/

# Links: user:password@host, then all after "?", then "#name=value".
s/(:(\\?\/){2})[^\/[:space:]"\x27@]*:[^[:space:]"\x27]*@/\1***@/g
s/(:(\\?\/){2})[^\/[:space:]"\x27]*@/\1***@/g
s/(^|[[:space:]"\x27(=])[^[:space:]"\x27(=:\/@]+:[^[:space:]"\x27\/@]+@([A-Za-z]|([0-9]+\.){3}[0-9])/\1***@\2/g
s/(:(\\?\/){2}[^[:space:]"\x27<>?#]*\?)[^[:space:]"\x27<>]+/\1***/g
s/(:(\\?\/){2}[^[:space:]"\x27<>#]*#)[^[:space:]"\x27<>]*(=|%3D)[^[:space:]"\x27<>]*/\1***/Ig
s/(hooks\.slack\.com\/services\/)[^[:space:]"\x27]+/\1***/g
s/((^|[^A-Za-z])sig(nature)?(=|%3D))[^[:space:]"&]+/\1***/Ig

# Headers.
s/(authorization[\\"\x27]*[[:space:]]*[:=][[:space:]]*[\\"\x27]*)[^\\"\x27]+/\1***/Ig
s/(bearer([[:space:]:=]|%20)+)[^[:space:]"\x27]+/\1***/Ig
s/(basic[[:space:]]+)[A-Za-z0-9+\/]{6,}=+/\1***/Ig

# Secrets by shape.
s/(^|[^A-Za-z0-9])(ksk_|gh[a-z]_|github_pat_|gl[a-z]{2,5}-|xox[a-z]-|xapp-|[rs]k_(live|test)_|whsec_|tskey-|sk-|AIza|ABSK|bedrock-api-key-)[A-Za-z0-9_+\/=-]{6,}/\1***/g
s/(^|[^A-Za-z0-9])(hf|npm)_[A-Za-z0-9]{20,}/\1***/g
s/(AKIA|ASIA)[0-9A-Z]{16}/***/g
s/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]*)*/***/g
s/[0-9]{6,}(:|%3A)[A-Za-z0-9_-]{25,}/***/Ig
s/(^|[^A-Za-z0-9])[0-9a-fA-F]{32,}($|[^A-Za-z0-9])/\1***\2/g
s/(^|[^A-Za-z0-9+\/])[A-Za-z0-9+\/]{40}($|[^A-Za-z0-9+\/])/\1***\2/g

# Secrets by name. \x02 marks a name that has a secret behind it. The mark comes
# off the names that a reader needs to understand an error.
s/(api|access|private|signing|encryption|account|master|shared)[ _-]*key|[_-]key|token|secret|passw|passphrase|[_-]pwd|credential|cookie|session[_-]?(id|key)|[_-]auth/&\x02/Ig
s/(secret)\x02(smanager)/\1\2/Ig
s/(arn:[^[:space:]]*:secret)\x02:/\1:/g
s/(max[A-Za-z_]*token)\x02(s)/\1\2/Ig
s/(Exception|Error|Providers|ClientTokenId):/\1\x01:/g
# JSON and Python: "name": "value", also inside a JSON text, and lists.
s/(\x02[A-Za-z0-9_\x02-]*"[[:space:]]*[:=][[:space:]]*")([^"\\]|\\.)*/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*\\+"[[:space:]]*[:=][[:space:]]*\\+")[^"\\]*/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*\x27[[:space:]]*[:=][[:space:]]*\x27)([^\x27\\]|\\.)*/\1***/g
s/(\x02[A-Za-z0-9_\x02-]*[\\"\x27]+[[:space:]]*:[[:space:]]*\[)[^]]*/\1***/g
# password: all of the line.
s/(pass(w|phrase)\x02[A-Za-z0-9_\x02-]*[[:space:]]*:[[:space:]]+)[^"\x27[:space:]].*/\1***/Ig
# name=value, name: value, name => value. Then --name value.
s/(\x02[A-Za-z0-9_\x02-]*( provided| supplied| given)?[[:space:]]*([:=]+>?|%3D|->)[[:space:]]*)("([^"\\]|\\.)*"|\x27[^\x27]*\x27|["\x27]?[^[:space:]"]+)/\1***/Ig
s/((^|[[:space:]"\x27])--[A-Za-z0-9\x02-]*\x02(ord|s|-string|-value)?[[:space:]]+)("[^"]*"|\x27[^\x27]*\x27|[^-[:space:]][^[:space:]]*)/\1***/g
s/((^|[[:space:]])(-u|--user)[[:space:]=]+)[^[:space:]:]+:[^[:space:]]+/\1***/g
# No sign between name and value: only a value with a digit in it.
s/((\x02[A-Za-z0-9_\x02-]*|(^|[^A-Za-z])key)([[:space:]]+(is|was))?[[:space:]]+["\x27]?)([A-Za-z_+=.~-]*[0-9][A-Za-z0-9_+\/=.~-]{7,}|[A-Za-z0-9_+=.~-]{7,}[0-9][A-Za-z0-9_+\/=.~-]*)/\1***/Ig
s/((^|[^A-Za-z])key["\x27]?[[:space:]]*[:=][[:space:]]*["\x27]?)[A-Za-z0-9_+\/=-]{16,}/\1***/Ig

# A name at the end of a line: the value is on the next one, unless that line
# is a message.
/\x02[A-Za-z0-9_\x02-]*[\\"\x27]*[[:space:]]*[:=][[:space:]]*["\x27|>{[-]*[[:space:]]*$/{
  s/[\x01\x02]//g
  $!{
    N
    /\n[[:space:]]*(\[[A-Z]|✗|✓|→|⚠|=====|$)|\n.*(-----BEGIN|:[[:space:]]*$|error|fail|fatal|denied|authorized|invalid|cannot|not found)/I{
      P
      D
    }
    s/\n.*/\n***/
  }
}
s/[\x01\x02]//g
