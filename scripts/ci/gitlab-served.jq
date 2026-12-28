# Prints "<file name> <sha256>" for the file GitLab serves under each name.
# Input: every package file of one generic package version.
# Rebuilds add duplicates and GitLab serves the newest upload,
# ignoring files that are pending deletion.
[.[] | select((.status // "default") == "default")]
| group_by(.file_name)[]
| max_by(.id)
| "\(.file_name) \(.file_sha256)"
