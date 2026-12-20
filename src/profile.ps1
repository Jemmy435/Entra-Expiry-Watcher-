# Runs once when a new worker starts. The watcher module lives in ./Modules, which Azure Functions
# adds to PSModulePath, so it loads without any download (Flex Consumption has no managed dependencies).
$ErrorActionPreference = 'Stop'
Import-Module -Name ExpiryWatcher
