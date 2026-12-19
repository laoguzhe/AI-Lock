import Foundation

let anthropic = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"
let github = "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
let aws = "AKIAIOSFODNN7EXAMPLE"
let password = "hunter2-value"
let bearer = "eyJhbGciOiJIUzI1NiJ9.payload"
let command = "git clone https://\(github)@github.com/x/y.git; aws configure set aws_access_key_id \(aws); "
    + "echo \(anthropic) | pbcopy; export password=\(password); curl -H 'Authorization: Bearer \(bearer)'"
let redacted = AgentHookRuntime.redact(command)
for secret in [anthropic, github, aws, password, bearer] {
    assert(!redacted.contains(secret), "Secret survived redaction: \(redacted)")
}
assert(redacted.contains("ghp_[REDACTED]") && redacted.contains("AKIA[REDACTED]") && redacted.contains("sk-[REDACTED]"))
assert(AgentHookRuntime.redact("open risk-assessment-document-v2.md") == "open risk-assessment-document-v2.md")
print("Agent hook redaction checks passed")
