//
//  LiApiB.c
//  moonlight-common-tv-b
//
//  Table d'appels de la seconde copie de moonlight-common-c (écran partagé tvOS).
//
//  Ce fichier est compilé uniquement dans la cible moonlight-common-tv-b, avec les
//  mêmes sources que moonlight-common-tv. La cible est prélinkée en un seul objet
//  (ld -r) qui n'exporte que LiApiB : toutes les fonctions et variables globales de
//  cette copie deviennent locales à l'objet et ne peuvent donc pas entrer en
//  conflit avec la copie normale, ni partager son état.
//
//  Ne rien ajouter d'autre ici : tout symbole externe supplémentaire fait échouer
//  le contrôle des symboles du CI (BuildScripts/check-lib-b-symbols.sh).
//

#include "../Limelight/Stream/LiApi.h"

const LI_API LiApiB = LI_API_INITIALIZER;
