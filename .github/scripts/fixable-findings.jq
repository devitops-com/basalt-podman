# fixable-findings.jq: a Trivy JSON report -> Markdown: the count of all findings and a table of the fixable ones (those
# with a fixed version). The release notes and the release job's summary publish only these; all findings, fixable or
# not, are in the repository's Security tab. Usage: jq -r -f fixable-findings.jq trivy.json
def key: [.PkgName, .InstalledVersion, .VulnerabilityID];
def rank: {"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3}[.Severity] // 4;
([.Results[]? | .Vulnerabilities[]?] | unique_by(key)) as $all
| ([$all[] | select((.FixedVersion // "") != "")] | sort_by(rank, .PkgName, .VulnerabilityID)) as $fix
| if ($fix | length) == 0 then
    "**Fixable findings: none** (\($all | length) findings in all, none with a fixed version yet)"
  else
    "**Fixable findings: \($fix | length)** (of \($all | length) in all; the others have no fixed version yet)\n\n"
    + "| Severity | Package | Installed | Fixed in | Finding |\n| --- | --- | --- | --- | --- |\n"
    + ($fix | map("| \(.Severity) | \(.PkgName) | \(.InstalledVersion) | \(.FixedVersion) | [\(.VulnerabilityID)]("
                  + (.PrimaryURL // ("https://avd.aquasec.com/nvd/" + (.VulnerabilityID | ascii_downcase))) + ") |")
             | join("\n"))
  end
