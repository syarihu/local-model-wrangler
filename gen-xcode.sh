#!/bin/bash
# Open or build the local-model-wrangler Swift package
cd "$(dirname "$0")"

echo "To open in Xcode:"
echo "  open Package.swift"
echo ""
echo "Or use the command line build:"
echo "  swift build -c release"
echo "  .build/release/local-model-wrangler"
