#!/bin/bash
#
# Contrôle des symboles de la seconde copie de moonlight-common-c (écran partagé tvOS).
#
# libmoonlight-common-tv-b.a est prélinkée en un seul objet qui ne doit exporter que
# _LiApiB. Tout autre symbole externe défini entrerait en conflit avec la copie
# normale de la lib ou, pire, partagerait silencieusement son état.
#
# Usage : check-lib-b-symbols.sh [chemin/vers/libmoonlight-common-tv-b.a ...]
# Sans argument, cherche les libs produites dans le DerivedData de Xcode.

set -euo pipefail

EXPECTED="_LiApiB"

if [ "$#" -gt 0 ]; then
    LIBS=("$@")
else
    SEARCH_ROOT="${DERIVED_DATA_DIR:-$HOME/Library/Developer/Xcode/DerivedData}"
    LIBS=()
    while IFS= read -r lib; do
        LIBS+=("$lib")
    done < <(find "$SEARCH_ROOT" -name "libmoonlight-common-tv-b.a" 2>/dev/null)
fi

if [ "${#LIBS[@]}" -eq 0 ]; then
    echo "ERREUR : aucune libmoonlight-common-tv-b.a trouvée. La cible a-t-elle été compilée ?"
    exit 1
fi

status=0
for lib in "${LIBS[@]}"; do
    echo "== $lib"
    if [ ! -f "$lib" ]; then
        echo "ERREUR : fichier introuvable."
        status=1
        continue
    fi

    echo "Objets dans l'archive : $(ar -t "$lib" | grep -vc '^__\.SYMDEF')"

    # Symboles externes définis (-g : externes, -U : définis uniquement).
    # Les lignes de symbole ont au moins 3 champs : adresse, type, nom.
    symbols=$(nm -gU "$lib" 2>/dev/null | awk 'NF >= 3 { print $NF }' | sort -u)
    count=$(printf '%s\n' "$symbols" | grep -c . || true)

    if [ "$symbols" = "$EXPECTED" ]; then
        echo "OK : seul $EXPECTED est exporté."
    else
        echo "ERREUR : $count symbole(s) externe(s) défini(s), attendu uniquement $EXPECTED."
        echo "Premiers symboles trouvés :"
        printf '%s\n' "$symbols" | head -40
        status=1
    fi
done

exit $status
