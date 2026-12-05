#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")/../.." && pwd)
audit="$project/Validation/InpaintingAudit"
: "${LUMORA_INPAINT_MODEL_PATH:?Set this to a verified, compiled LaMa.mlmodelc directory}"
workspace=$(mktemp -d "${TMPDIR:-/tmp}/lumora-inpainting.XXXXXX")
mkdir -p "$workspace/Tests"
ln -s "$project/Lumora" "$workspace/Lumora"
cp "$audit"/{Baseline,Benchmark,ExperimentalInpaintingRenderer,ExperimentalInpaintingTests,InpaintingShadow,Photos}.swift "$workspace/Tests/"
for suite in CreativeAndRepairFeedbackTests EraserObjectTests InpaintingPipelineTests; do
    cp "$project/Validation/Tests/LumoraCoreTests/$suite.swift" "$workspace/Tests/"
done

# Isolate the same production sources at macOS 15+ because unrelated Metal
# renderers use a macOS 15 API and the main package still targets macOS 14.
python="${PYTHON:-python3}"
"$python" - "$project/Package.swift" "$workspace/Package.swift" <<'PY'
from pathlib import Path
import sys
manifest = Path(sys.argv[1]).read_text().replace(".macOS(.v14)", ".macOS(.v15)")
manifest = manifest.split('        .testTarget(name: "LumoraCoreTests"')[0]
manifest += '''        .testTarget(name: "LumoraCoreTests", dependencies: ["LumoraCore"], path: "Tests")
    ]
)
'''
Path(sys.argv[2]).write_text(manifest)
PY
export LUMORA_ERASER_CORPUS="${LUMORA_ERASER_CORPUS:-$workspace/corpus}"
"$python" "$audit/fixtures.py" "$LUMORA_ERASER_CORPUS"
if [[ -n "${LUMORA_ERASER_PHOTOS:-}" ]]; then
    "$python" "$audit/photo_shadow_annotations.py" "$LUMORA_ERASER_PHOTOS"
fi
swift test --package-path "$workspace" --build-system native --no-parallel --jobs 6 | tee "$workspace/swift.log"
"$python" "$audit/metrics.py" "$LUMORA_ERASER_CORPUS" "$workspace/metrics.csv"
printf 'Validation outputs at %s\n' "$workspace"
