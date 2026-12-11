#!/bin/bash
# Generates a small fake library (synthetic tones, gradient covers) for development.
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)/dev-music"

# album <artist> <title> <year> <genre> <ext> <color1> <color2> <base_hz> <track titles...>
album() {
  local artist="$1" title="$2" year="$3" genre="$4" ext="$5" c0="$6" c1="$7" hz="$8"
  shift 8
  local dir="$root/$artist/$title"
  mkdir -p "$dir"
  ffmpeg -loglevel error -y -f lavfi -i "gradients=s=600x600:c0=$c0:c1=$c1:x0=0:y0=0:x1=600:y1=600" \
    -frames:v 1 "$dir/cover.jpg"
  local n=1
  for track in "$@"; do
    ffmpeg -loglevel error -y -f lavfi -i "sine=frequency=$((hz + n * 40)):duration=$((20 + n * 3))" \
      -af "volume=0.3" \
      -metadata artist="$artist" -metadata album_artist="$artist" -metadata album="$title" \
      -metadata title="$track" -metadata track="$n" -metadata date="$year" -metadata genre="$genre" \
      "$dir/$(printf '%02d' "$n") - $track.$ext"
    n=$((n + 1))
  done
}

album "Les Érables" "Matins d'hiver" 2019 "Folk" mp3 0x1d3557 0xa8dadc 220 \
  "Premier givre" "Café chaud" "La route blanche" "Retour au chalet"
album "Les Érables" "Été indien" 2022 "Folk" m4a 0xe76f51 0xf4a261 260 \
  "Feuilles rouges" "Le quai" "Dernière baignade"
album "Camille Aubin" "Petites lumières" 2021 "Pop" flac 0x6a4c93 0xff99c8 330 \
  "Lanternes" "À demain" "Le grand saut" "Sous la pluie"
album "Orchestre du Salon" "Valses pour dimanche" 2015 "Classique" mp3 0x264653 0x2a9d8f 180 \
  "Valse en bleu" "Valse du jardin"
album "DJ Marmotte" "Réveil à midi" 2024 "Électro" m4a 0x03071e 0xffba08 400 \
  "Bâillement" "Grille-pain" "Pantoufles"
album "Zoé & Théo" "Comptines du soir" 2023 "Enfants" mp3 0x386641 0xf2e8cf 300 \
  "Le hibou" "La lune ronde" "Dodo les amis"

echo "Test library written to $root"
