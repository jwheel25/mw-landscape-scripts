# Reads LANDSCAPE_BASE_URL, LANDSCAPE_ACCESS_KEY, LANDSCAPE_SECRET_KEY from
# the environment — CI maps the existing LANDSCAPE_API_URI / LANDSCAPE_API_KEY
# / LANDSCAPE_API_SECRET secrets onto these names in the workflow's `env:`
# block, so nothing needs renaming in GitHub.
provider "landscape" {}
