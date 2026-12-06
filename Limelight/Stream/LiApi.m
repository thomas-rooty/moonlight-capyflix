//
//  LiApi.m
//  Moonlight
//
//  Table d'appels de la copie A de moonlight-common-c (symboles d'origine).
//  La table de la copie B est définie dans moonlight-common/LiApiB.c.
//

#import "LiApi.h"

#if TARGET_OS_TV

const LI_API LiApiA = LI_API_INITIALIZER;

// Référence LiApiB depuis l'app pour que l'éditeur de liens charge toujours la
// seconde copie de la lib : si ses symboles n'étaient pas masqués, le link
// échouerait ici sur des symboles en double au lieu de passer inaperçu.
const LI_API* LiApiForSlot(int slot)
{
    return slot == 0 ? &LiApiA : &LiApiB;
}

#endif
