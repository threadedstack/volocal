#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/LLM/CompactionJob.swift Volocal/LLM/NoteWriters.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/Pipeline/NoteJob.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Settings/RuleEditorView.swift Volocal/Debug/HarnessCommandsRules.swift Volocal/Debug/HarnessCommandsCompact.swift scripts/mac-llm-server.sh
# serial-audio
# R01c on the remote path (context plan 4.13, estimated 4 minutes): validation/r01-memory.sh with the Mac's llama-server writing the note.
exec env R01C_PATH=remote "$(dirname "$0")/r01-memory.sh" "$@"
