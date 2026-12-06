//
//  LiApi.h
//  Moonlight
//
//  Table d'appels vers une copie de moonlight-common-c.
//
//  moonlight-common-c garde l'état d'une connexion dans des variables globales :
//  une copie de la lib ne peut piloter qu'un seul stream. L'écran partagé (tvOS)
//  lie donc deux copies de la lib dans l'app :
//    - LiApiA : la copie normale (libmoonlight-common-tv.a), symboles d'origine ;
//    - LiApiB : la seconde copie (libmoonlight-common-tv-b.a), prélinkée en un seul
//      objet dont LiApiB est l'unique symbole exporté.
//  Tout appel qui doit atteindre un stream précis passe par l'une de ces tables.
//
//  En-tête C pur : il est inclus par l'app (Objective-C) et par LiApiB.c.
//

#pragma once

#include "Limelight.h"

#ifdef __cplusplus
extern "C" {
#endif

// Fonctions de la lib qui lisent ou modifient l'état d'une connexion.
// Les fonctions sans état (LiTestClientConnectivity, LiStringifyPortFlags,
// LiGetLaunchUrlQueryParameters...) ne sont pas listées : elles restent sur la copie A.
#define LI_API_FUNCTIONS(X) \
    X(LiInitializeStreamConfiguration) \
    X(LiInitializeVideoCallbacks) \
    X(LiInitializeAudioCallbacks) \
    X(LiInitializeConnectionCallbacks) \
    X(LiInitializeServerInformation) \
    X(LiStartConnection) \
    X(LiStopConnection) \
    X(LiInterruptConnection) \
    X(LiGetStageName) \
    X(LiGetPortFlagsFromStage) \
    X(LiGetPortFlagsFromTerminationErrorCode) \
    X(LiGetEstimatedRttInfo) \
    X(LiGetCurrentHostDisplayHdrMode) \
    X(LiGetHdrMetadata) \
    X(LiRequestIdrFrame) \
    X(LiPollNextVideoFrame) \
    X(LiCompleteVideoFrame) \
    X(LiGetPendingVideoFrames) \
    X(LiGetPendingAudioFrames) \
    X(LiGetPendingAudioDuration)

typedef struct _LI_API {
#define LI_API_FIELD(name) __typeof__(name) *name;
    LI_API_FUNCTIONS(LI_API_FIELD)
#undef LI_API_FIELD
} LI_API;

// Initialiseur de table : chaque champ pointe vers la fonction du même nom,
// telle qu'elle est résolue dans l'unité de compilation qui l'utilise.
#define LI_API_INIT_FIELD(name) .name = name,
#define LI_API_INITIALIZER { LI_API_FUNCTIONS(LI_API_INIT_FIELD) }

extern const LI_API LiApiA;
extern const LI_API LiApiB; // tvOS uniquement

// Table de la copie associée à un emplacement (slot) :
// 0 = copie A (mode normal, et moitié gauche en écran partagé),
// 1 = copie B (moitié droite), sur tvOS uniquement. Hors tvOS, renvoie toujours la copie A.
const LI_API* LiApiForSlot(int slot);

#ifdef __cplusplus
}
#endif
