#!/data/local/tmp/pixel/bin/bash
# Transcribe un WAV 16 kHz con Vosk o Parakeet CTC (sherpa-onnx, CPU). Imprime la línea JSON del resultado.
# uso: stt_sherpa.sh vosk|parakeet archivo.wav
S=/data/local/tmp/pixel/work/stt-sherpa; M=$1; W=$2
R=$S/runtime/; export LD_LIBRARY_PATH=${R}lib
case $M in
  vosk) A=(--kaldi-model-dir=$S/models/vosk) ;;
  parakeet) A=(--nemo-ctc-model=$S/models/parakeet/model.int8.onnx --tokens=$S/models/parakeet/tokens.txt) ;;
  *) echo "ERR modelo desconocido: $M"; exit 2 ;;
esac
[ -f "$W" ] || { echo "ERR no existe $W"; exit 2; }
${R}bin/sherpa-onnx-offline "${A[@]}" --num-threads=4 "$W" 2>&1 | grep '^{"lang"' | head -1
