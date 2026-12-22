#!/bin/bash
set -euo pipefail
# Downloads the natural voice (Supertonic 3 by Supertone, OpenRAIL-M licence, about 134 MB) from Hugging Face.
# and the transcriber (Parakeet Redux by NVIDIA and moondream, CC BY 4.0, about 214 MB).
MODELS="$HOME/Library/Application Support/Rot/Models"
get() {
    [[ -s "$FOLDER/$2" ]] && return
    mkdir -p "$(dirname "$FOLDER/$2")"
    curl -fL --retry 3 --silent --show-error "$BASE/$1" -o "$FOLDER/$2.part"
    mv "$FOLDER/$2.part" "$FOLDER/$2"
}
model() {
    local file
    for file in coremldata.bin model.mil weights/weight.bin analytics/coremldata.bin; do get "$1.mlmodelc/$file" "$(basename "$1").mlmodelc/$file"; done
}

FOLDER="$MODELS/supertonic-3"
BASE="https://huggingface.co/FluidInference/supertonic-3-coreml/resolve/2b5b939dfa1bca362c5212dcafeb8aadde90b1bc"
for name in DurationPredictor_v2 TextEncoder_v2 Vocoder VectorEstimatorVariants/VectorEstimator_v2_int8; do model "$name"; done
for file in LICENSE tts.json unicode_indexer.json voice_styles/{F,M}{1,2,3,4,5}.json; do get "$file" "$file"; done

FOLDER="$MODELS/parakeet-redux"
BASE="https://huggingface.co/FluidInference/parakeet-redux-coreml/resolve/8c5ef97a29cd120dc76b354b3f22b7fec3b486f9"
for name in Preprocessor Encoder Decoder JointDecisionv3; do model "$name"; done
for file in README.md config.json parakeet_vocab.json; do get "$file" "$file"; done
echo "The models are in $MODELS"
