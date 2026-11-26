# Authentication is explicit in each invocation; do not inherit an Azure context.
Disable-AzContextAutosave -Scope Process | Out-Null
