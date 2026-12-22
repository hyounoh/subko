#!/bin/zsh
# 품질 스파이크: 인식 프리셋 × 샘플의 CER과 처리 속도를 잰다.
# 사용법: Spike/run-recognition.sh  (먼저 swift build -c release)
set -u
cd "$(dirname "$0")/.."
BIN=.build/release/subko
OUT=Spike/out
mkdir -p $OUT
echo "preset\tsample\tCER\tRTF\tpeakMB\tsentences" > $OUT/recognition.tsv
for preset in fast balanced accurate; do
  for sample in clean.aiff fast.aiff noisy.wav; do
    name=${sample%.*}
    $BIN transcribe Spike/samples/$sample --preset $preset > $OUT/$name.$preset.txt 2> $OUT/$name.$preset.err
    sed -E 's/^\[[^]]*\] //' $OUT/$name.$preset.txt > $OUT/$name.$preset.plain.txt
    cer=$($BIN cer --reference Spike/samples/script.ja.txt --hypothesis $OUT/$name.$preset.plain.txt | awk '{print $2}')
    stats=$(tail -1 $OUT/$name.$preset.err)
    rtf=$(echo "$stats" | sed -E 's/.*영상 길이의 ([0-9.]+)배.*/\1/')
    mem=$(echo "$stats" | sed -E 's/.*최대 메모리 ([0-9]+)MB.*/\1/')
    count=$(echo "$stats" | sed -E 's/.*문장 ([0-9]+)개.*/\1/')
    echo "$preset\t$name\t$cer\t$rtf\t$mem\t$count" | tee -a $OUT/recognition.tsv
  done
done
