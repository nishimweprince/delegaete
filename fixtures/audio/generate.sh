#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build/audio-fixture
say -v Samantha -o .build/audio-fixture/remote.aiff 'How would you design a system to handle retries?'
say -v Alex -o .build/audio-fixture/local.aiff 'I would start by clarifying the delivery guarantees.'
for track in remote local; do
  afconvert -f WAVE -d LEI16@16000 -c 1 ".build/audio-fixture/$track.aiff" ".build/audio-fixture/$track.wav"
done
