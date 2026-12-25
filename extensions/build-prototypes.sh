#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
PROTOTYPE_DIR="build/prototypes"
mkdir -p "$PROTOTYPE_DIR"
swiftc -swift-version 5 -target arm64-apple-macos14.0 FileModels.swift extensions/AuditPipeline.swift extensions/AuditEventBuffer.swift extensions/AuditLineage.swift extensions/AuditIPC.swift extensions/EndpointSecurity/AuditIPCService.swift extensions/EndpointSecurity/main.swift -lEndpointSecurity -o "$PROTOTYPE_DIR/AILockAuditPrototype"
echo 'Compiled development prototype only; no packaging, privileged launch, installation or activation.'
