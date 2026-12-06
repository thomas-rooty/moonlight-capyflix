//
//  SplitStreamViewController.h
//  Moonlight
//
//  Écran partagé (tvOS uniquement) : deux streams côte à côte, un par PC.
//  Chaque moitié a sa propre copie de moonlight-common-c (slot 0 à gauche,
//  slot 1 à droite). Aucune entrée n'est envoyée aux PC.
//

#import <UIKit/UIKit.h>
#import "StreamConfiguration.h"

#if TARGET_OS_TV

@interface SplitStreamViewController : UIViewController

// configs et names contiennent exactement deux éléments : la moitié gauche
// puis la moitié droite. names sert à l'affichage et aux logs.
- (instancetype)initWithConfigs:(NSArray<StreamConfiguration*>*)configs
                          names:(NSArray<NSString*>*)names;

// Adapte une configuration de stream normale à une moitié d'écran :
// 1080p maximum, 60 FPS maximum, stéréo, SDR, aucune manette annoncée au PC.
+ (void)applySplitProfileToConfig:(StreamConfiguration*)config;

@end

#endif
