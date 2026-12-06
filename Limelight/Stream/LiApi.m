//
//  LiApi.m
//  Moonlight
//
//  Table d'appels de la copie A de moonlight-common-c (symboles d'origine).
//  La table de la copie B est définie dans moonlight-common/LiApiB.c.
//

#import "LiApi.h"

const LI_API LiApiA = LI_API_INITIALIZER;

const LI_API* LiApiForSlot(int slot)
{
#if TARGET_OS_TV
    // Référencer LiApiB ici fait aussi charger la seconde copie de la lib par
    // l'éditeur de liens : si ses symboles n'étaient pas masqués, le link
    // échouerait sur des symboles en double au lieu de passer inaperçu.
    if (slot == 1) {
        return &LiApiB;
    }
#endif
    return &LiApiA;
}
