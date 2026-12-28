# Prints "<channel> <package id> <version>" for each package to prune.
# Input: every generic package matching "lantern", which GitLab matches
# loosely, so production and beta packages both arrive here.
# Args: $keep production versions to keep, and $latest, the tag of the
# release that permalink/latest downloads resolve through.
#
# Keeps the newest $keep production versions, never the $latest release
# (partial releases use slots too), and only betas whose base version is
# newer than the newest production version.

def key: split("-")[0] | split(".") | map(tonumber? // 0);

([.[] | select(.name == "lantern")] | sort_by(.version | key) | reverse) as $production
| ($production[0].version // null) as $current
| if $current == null then empty else
    ($production[$keep:][]
      | select("v\(.version)" != $latest)
      | "production \(.id) \(.version)"),
    (.[]
      | select(.name == "lantern-beta" and (.version | key) <= ($current | key))
      | "beta \(.id) \(.version)")
  end
