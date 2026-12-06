//
//  SplitAudioMixer.h
//  Moonlight
//
//  Mixeur audio de l'écran partagé (tvOS uniquement).
//
//  Sur tvOS, SDL n'accepte qu'un seul périphérique de sortie ouvert à la fois.
//  Les deux streams de l'écran partagé écrivent donc leur son décodé dans ce
//  mixeur, qui additionne les deux vers un unique périphérique SDL.
//  Le mode normal (un seul stream) ne passe pas par ici.
//

#include <TargetConditionals.h>

#if TARGET_OS_TV

#include <stdbool.h>

// Une entrée par slot de Connection
#define SPLIT_AUDIO_MIXER_INPUT_COUNT 2

// Gain appliqué à chaque stream de l'écran partagé : -6 dB, pour que la somme
// de deux streams à plein volume ne sature pas.
#define SPLIT_AUDIO_MIXER_DEFAULT_GAIN 0.5f

// Ouvre une entrée du mixeur. Le périphérique audio est ouvert avec la
// première entrée et fermé avec la dernière. Seul le son stéréo est accepté,
// et toutes les entrées doivent avoir la même fréquence d'échantillonnage.
// Renvoie false si l'entrée ne peut pas être ouverte : le stream reste alors muet.
bool SplitAudioMixerOpenInput(int input, int sampleRate, int channelCount, int samplesPerFrame);

// Ferme une entrée ouverte par SplitAudioMixerOpenInput. Sans effet sinon.
void SplitAudioMixerCloseInput(int input);

// Ajoute du son décodé (16 bits, stéréo entrelacée) à une entrée. Bloque un
// court instant si trop de son attend déjà d'être joué, comme le fait la
// lecture audio du mode normal.
void SplitAudioMixerWrite(int input, const short* samples, int frameCount);

// Change le volume d'une entrée (0.0 = muet, 1.0 = volume d'origine). Le
// changement est appliqué progressivement sur quelques millisecondes, et il
// est conservé quand l'entrée est fermée : il peut donc être réglé avant le
// démarrage d'un stream.
void SplitAudioMixerSetGain(int input, float gain);

#endif
