//
// 2.3. Самая длинная цепочка домино. Objective-C + Foundation.
//
// Вход: файл dominoes.txt в текущем каталоге или аргументы командной строки.
// Первое число — количество костяшек, далее пары чисел 0..6.
// Выход: длина цепочки, сама цепочка, статистика рекурсии и проверка.
//

#import <Foundation/Foundation.h>

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_TILES 1000
#define WARN_TILES 24

typedef struct { int a; int b; } Tile;

static Tile *gTiles = NULL;      // все костяшки
static BOOL *gUsed = NULL;       // костяшки, уже стоящие в цепочке
static int *gCurTile = NULL;     // индексы текущей цепочки
static int *gCurOri = NULL;      // 0: a-b, 1: b-a
static int *gBestTile = NULL;    // лучшая найденная цепочка
static int *gBestOri = NULL;
static int gN = 0;
static int gBestLen = 0;
static long gNodes = 0;          // посещённые узлы рекурсии
static long gBranchesCut = 0;    // отсечённые ветви

static void die(int code, NSString *message)
{
    fprintf(stderr, "error: %s\n", [message UTF8String]);
    exit(code);
}

// Разбор целого числа целиком: "12" -> да, "" и "12x" -> нет.
static BOOL parseInt(NSString *text, long *value)
{
    const char *raw = [text UTF8String];
    char *end = NULL;

    if (raw == NULL) return NO;
    errno = 0;
    long parsed = strtol(raw, &end, 10);
    if (errno != 0 || end == raw || *end != '\0') return NO;
    *value = parsed;
    return YES;
}

// Все слова строки, разделённые пробелами и переводами строк.
static NSArray<NSString *> *splitTokens(NSString *text)
{
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    NSCharacterSet *spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:spaces]) {
        if (part.length > 0) [tokens addObject:part];
    }
    return tokens;
}

// Рекурсивный перебор с возвратом: open — свободное число на правом конце.
static void extend(int open, int length)
{
    gNodes++;

    if (length > gBestLen) {
        gBestLen = length;
        memcpy(gBestTile, gCurTile, sizeof(int) * (size_t)length);
        memcpy(gBestOri, gCurOri, sizeof(int) * (size_t)length);
    }

    // Отсечение: даже все оставшиеся костяшки не позволяют побить максимум.
    if (length + (gN - length) <= gBestLen) {
        gBranchesCut++;
        return;
    }

    for (int i = 0; i < gN; i++) {
        if (gUsed[i]) continue;

        if (length == 0) {
            // Первую костяшку можно положить любой стороной.
            for (int ori = 0; ori < 2; ori++) {
                if (ori == 1 && gTiles[i].a == gTiles[i].b) break;
                gUsed[i] = YES;
                gCurTile[length] = i;
                gCurOri[length] = ori;
                extend(ori == 0 ? gTiles[i].b : gTiles[i].a, length + 1);
                gUsed[i] = NO;
            }
        } else if (gTiles[i].a == open) {
            gUsed[i] = YES;
            gCurTile[length] = i;
            gCurOri[length] = 0;
            extend(gTiles[i].b, length + 1);
            gUsed[i] = NO;
        } else if (gTiles[i].b == open) {
            gUsed[i] = YES;
            gCurTile[length] = i;
            gCurOri[length] = 1;
            extend(gTiles[i].a, length + 1);
            gUsed[i] = NO;
        }
    }
}

// Сторона костяшки в выбранной ориентации: right == 0 — левая, right == 1 — правая.
static int side(int tileIndex, int ori, BOOL right)
{
    BOOL flipped = (ori == 1);
    if (right) return flipped ? gTiles[tileIndex].a : gTiles[tileIndex].b;
    return flipped ? gTiles[tileIndex].b : gTiles[tileIndex].a;
}

// Независимая проверка: костяшки не повторяются, все стыки совпадают.
static BOOL validateChain(void)
{
    if (gBestLen < 0 || gBestLen > gN) return NO;

    BOOL *seen = calloc((size_t)(gN > 0 ? gN : 1), sizeof(BOOL));
    if (seen == NULL) return NO;

    BOOL ok = YES;
    int previousRight = -1;
    for (int k = 0; k < gBestLen && ok; k++) {
        int tileIndex = gBestTile[k];
        int ori = gBestOri[k];
        if (tileIndex < 0 || tileIndex >= gN || (ori != 0 && ori != 1) || seen[tileIndex]) {
            ok = NO;
            break;
        }
        seen[tileIndex] = YES;
        int left = side(tileIndex, ori, NO);
        int right = side(tileIndex, ori, YES);
        if (left < 0 || left > 6 || right < 0 || right > 6) ok = NO;
        if (ok && k > 0 && left != previousRight) ok = NO;
        previousRight = right;
    }

    free(seen);
    return ok;
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSMutableArray<NSString *> *tokens = [NSMutableArray array];

        if (argc > 1) {
            for (int i = 1; i < argc; i++) {
                NSString *arg = [NSString stringWithUTF8String:argv[i]];
                if (arg == nil) die(2, [NSString stringWithFormat:@"argument %d is not valid UTF-8", i]);
                [tokens addObjectsFromArray:splitTokens(arg)];
            }
        } else {
            NSString *path = @"dominoes.txt";
            NSError *error = nil;
            NSString *text = [NSString stringWithContentsOfFile:path
                                                       encoding:NSUTF8StringEncoding
                                                          error:&error];
            if (text == nil) {
                fprintf(stderr, "error: cannot read %s: %s\n", [path UTF8String],
                        error != nil ? [[error localizedDescription] UTF8String] : "unknown error");
                fprintf(stderr, "usage: domino [count a1 b1 a2 b2 ...]\n");
                return 1;
            }
            [tokens addObjectsFromArray:splitTokens(text)];
        }

        if (tokens.count == 0)
            die(2, @"empty input: expected tile count and 2*count pip values");

        long declared = 0;
        if (!parseInt(tokens[0], &declared))
            die(2, [NSString stringWithFormat:@"invalid tile count '%@'", tokens[0]]);
        if (declared < 0)
            die(2, [NSString stringWithFormat:@"tile count must be non-negative, got %ld", declared]);
        if (declared > MAX_TILES)
            die(2, [NSString stringWithFormat:@"too many tiles: %ld (maximum is %d)", declared, MAX_TILES]);

        unsigned long expected = 1UL + 2UL * (unsigned long)declared;
        if (tokens.count != expected)
            die(2, [NSString stringWithFormat:@"expected %lu numbers (%ld tiles), got %lu",
                                              expected, declared, (unsigned long)tokens.count]);

        gN = (int)declared;
        if (gN > 0) {
            gTiles = calloc((size_t)gN, sizeof(Tile));
            gUsed = calloc((size_t)gN, sizeof(BOOL));
            gCurTile = calloc((size_t)gN, sizeof(int));
            gCurOri = calloc((size_t)gN, sizeof(int));
            gBestTile = calloc((size_t)gN, sizeof(int));
            gBestOri = calloc((size_t)gN, sizeof(int));
            if (gTiles == NULL || gUsed == NULL || gCurTile == NULL ||
                gCurOri == NULL || gBestTile == NULL || gBestOri == NULL)
                die(2, @"out of memory");
        }

        for (int i = 0; i < gN; i++) {
            long a = 0;
            long b = 0;
            if (!parseInt(tokens[1 + 2 * i], &a) || !parseInt(tokens[2 + 2 * i], &b))
                die(2, [NSString stringWithFormat:@"tile %d: pips must be integers", i + 1]);
            if (a < 0 || a > 6 || b < 0 || b > 6)
                die(2, [NSString stringWithFormat:@"tile %d: pips must be in 0..6, got %ld-%ld",
                                                  i + 1, a, b]);
            gTiles[i].a = (int)a;
            gTiles[i].b = (int)b;
        }

        if (gN > WARN_TILES) {
            fprintf(stderr, "warning: %d tiles is more than %d, exhaustive backtracking may take "
                            "a long time; pruning by the upper bound is enabled\n", gN, WARN_TILES);
        }

        if (gN > 0) extend(0, 0);

        BOOL valid = validateChain();

        printf("tiles=%d\n", gN);
        printf("best_length=%d\n", gBestLen);
        if (gBestLen == 0) {
            printf("chain:\n");
        } else {
            NSMutableString *chain = [NSMutableString string];
            for (int k = 0; k < gBestLen; k++) {
                if (k > 0) [chain appendString:@" "];
                [chain appendFormat:@"%d-%d", side(gBestTile[k], gBestOri[k], NO),
                                             side(gBestTile[k], gBestOri[k], YES)];
            }
            printf("chain: %s\n", [chain UTF8String]);
        }
        printf("nodes=%ld\n", gNodes);
        printf("branches_cut=%ld\n", gBranchesCut);
        printf("valid=%s\n", valid ? "yes" : "no");

        free(gTiles);
        free(gUsed);
        free(gCurTile);
        free(gCurOri);
        free(gBestTile);
        free(gBestOri);

        return valid ? 0 : 5;
    }
}