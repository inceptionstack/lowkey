"""Run the --query of bucket_is_only_lowkeys (uninstall.sh, path in argv[1]) with
jmespath, the library the AWS CLI uses. Prints how many foreign keys it finds in
each made-up answer of list-object-versions."""
import re
import sys

import jmespath

text = open(sys.argv[1], encoding="utf-8").read()
func = text[text.index("bucket_is_only_lowkeys() {"):]
part = re.search(r' q="([^"]*)"', func).group(1)
query = re.search(r'--query "([^"]*)"', func).group(1).replace("${q}", part).replace("\\`", "`")


def keys(*names):
    return [{"Key": name, "VersionId": "null"} for name in names]


print(*(len(jmespath.search(query, answer)) for answer in (
    {},
    {"Versions": keys("lowkey/template.yaml", "loki-agent/terraform.tfstate")},
    {"Versions": keys("lowkey/template.yaml", "report.csv")},
    {"DeleteMarkers": keys("\n")},
    {"Versions": keys("lowkey-notes.txt")},
    {"Versions": keys("a"), "DeleteMarkers": keys("b", "lowkey/x")},
)))
