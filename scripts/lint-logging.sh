#!/usr/bin/env bash
# Fails if any app source constructs an os.Logger / uses os_log outside Debug/VLog.swift
# (every log line must go through VLog so it is `.public` and reaches the file sink).
cd "$(dirname "$0")/.."
bad=$(grep -rnE "Logger\(subsystem|os_log\(|OSLog\(subsystem" Volocal --include='*.swift' | grep -v "Volocal/Debug/VLog.swift" || true)
if [ -n "$bad" ]; then echo "LINT FAIL: use VLog.logger(...) instead of os.Logger:"; echo "$bad"; exit 1; fi
echo "lint-logging OK"
