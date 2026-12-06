//
//  SplitStreamViewController.h
//  Moonlight
//
//  Écran partagé (tvOS uniquement) : deux streams l'un au-dessus de l'autre,
//  un par PC, chacun sur toute la largeur de l'écran. Chaque moitié a sa
//  propre copie de moonlight-common-c (slot 0 en haut, slot 1 en bas).
//  Aucune entrée n'est envoyée aux PC.
//

#import <UIKit/UIKit.h>
#import "StreamConfiguration.h"

#if TARGET_OS_TV

@interface SplitStreamViewController : UIViewController

// configs et names contiennent exactement deux éléments : la moitié du haut
// puis celle du bas. names sert à l'affichage et aux logs.
- (instancetype)initWithConfigs:(NSArray<StreamConfiguration*>*)configs
                          names:(NSArray<NSString*>*)names;

// Adapte une configuration de stream normale à une moitié d'écran : image
// de la largeur de l'écran et de la moitié de sa hauteur (3840x1080 sur une
// TV 4K), 60 FPS maximum, moitié du débit, stéréo, SDR, aucune manette
// annoncée au PC.
+ (void)applySplitProfileToConfig:(StreamConfiguration*)config;

@end

#endif
