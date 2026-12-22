#!/bin/zsh
# 대용량 검증: 10GB 이상·2시간 이상 영상으로 강제 종료 후 재개, 메모리 피크, 소요 시간을 잰다.
# 사용법: Spike/run-large.sh <영상 파일>
set -u
cd "$(dirname "$0")/.."
FILE=${1:-Spike/large/long.mkv}
BIN=.build/release/subko
CACHE=Spike/out/large-cache
OUT=Spike/out/large.log
rm -rf $CACHE "${FILE%.*}.ko.srt"
: > $OUT

echo "[1] 처리 시작 후 150초 뒤 강제 종료(kill -9)" | tee -a $OUT
$BIN run "$FILE" --cache-dir $CACHE > /dev/null 2> Spike/out/large.phase1.err &
PID=$!
PEAK=0
for i in $(seq 1 150); do
  sleep 1
  RSS=$(ps -o rss= -p $PID 2>/dev/null | tr -d ' ')
  [ -n "$RSS" ] && [ "$RSS" -gt "$PEAK" ] && PEAK=$RSS
done
kill -9 $PID 2>/dev/null
wait $PID 2>/dev/null
DONE=$(ls $CACHE/jobs/*/chunks 2>/dev/null | wc -l | tr -d ' ')
echo "    종료 시점까지 끝낸 구간: ${DONE}개, 메모리 최대 $((PEAK/1024))MB" | tee -a $OUT
echo "    자막 파일 존재 여부: $([ -f "${FILE%.*}.ko.srt" ] && echo 있음 || echo 없음)" | tee -a $OUT
echo "    캐시 폴더 크기: $(du -sh $CACHE | cut -f1)" | tee -a $OUT

echo "[2] 다시 실행(이어서 처리)" | tee -a $OUT
/usr/bin/time -l $BIN run "$FILE" --cache-dir $CACHE > Spike/out/large.phase2.out 2> Spike/out/large.phase2.err
tr '\r' '\n' < Spike/out/large.phase2.err | grep -E "완료:|이전 작업|실패" | tee -a $OUT
grep -E "maximum resident set size|real" Spike/out/large.phase2.err | tee -a $OUT
echo "    캐시 폴더 크기: $(du -sh $CACHE | cut -f1)" | tee -a $OUT
echo "    자막 파일: $(ls -la "${FILE%.*}.ko.srt" | awk '{print $5}') bytes, 큐 $(grep -c -- '-->' "${FILE%.*}.ko.srt")개" | tee -a $OUT

echo "[3] 한 번 더 실행(전부 캐시 재사용)" | tee -a $OUT
/usr/bin/time -l $BIN run "$FILE" --cache-dir $CACHE --overwrite > /dev/null 2> Spike/out/large.phase3.err
tr '\r' '\n' < Spike/out/large.phase3.err | grep -E "완료:|이전 작업|실패" | tee -a $OUT
grep -E "real" Spike/out/large.phase3.err | tee -a $OUT
