#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
抠图助手 app icon 生成器（可复现）。

配色取自 App 内部：深绿黑背景 #0A100F~#1E2C28 + 青柠 accent #C9F27B。
主体是一枚青柠色叶片剪影（与首页 hero 的盆栽呼应），底部留短叶柄：
- 变体 A「grid」：底色带极淡的透明棋盘格纹理，暗示"透明背景"。
- 变体 B「ring」：叶子外围一圈蚁行线（marching ants）虚线圆环，暗示"选区/抠出"。

用法：
  python tools/gen_icon.py            # 生成两个变体的预览 + 把 A 写入应用资源
  python tools/gen_icon.py ring       # 把 B 写入应用资源

输出（预览）：docs/icon-option-a.png、docs/icon-option-b.png
输出（资源）：AppScope/resources/base/media/app_icon.png
              entry/src/main/resources/base/media/app_icon.png
              （startWindowIcon 已指向 $media:app_icon，不再需要单独的 startIcon.png）
"""
import math
import os
import sys
from PIL import Image, ImageDraw, ImageFilter

OUT_SIZE = 512          # 桌面上最大也就 ~256px，512 足够且省包体
SS = 8
S = OUT_SIZE * SS

BG_TOP = (30, 44, 40)       # #1E2C28
BG_BOTTOM = (10, 16, 15)    # #0A100F
ACCENT = (201, 242, 123)    # #C9F27B

LEAF_R = 0.305              # 透镜半径（相对画布边长）
LEAF_D = 0.191              # 两圆间距的一半
LEAF_TILT = -36


def lerp(a, b, t):
    return tuple(round(a[i] + (b[i] - a[i]) * t) for i in range(3))


def background():
    img = Image.new('RGBA', (S, S), BG_BOTTOM + (255,))
    d = ImageDraw.Draw(img)
    step = 8
    for y in range(0, S, step):
        for x in range(0, S, step):
            t = (x + y) / (2.0 * S)
            d.rectangle([x, y, x + step - 1, y + step - 1], fill=lerp(BG_TOP, BG_BOTTOM, t))
    return img


def add_grid(img, cells=18, alpha=5):
    """极淡棋盘格：只提亮一半格子，远看仍是纯背景。"""
    cell = S // cells
    grid = Image.new('RGBA', (S, S), (0, 0, 0, 0))
    gd = ImageDraw.Draw(grid)
    for gy in range(cells):
        for gx in range(cells):
            if (gx + gy) % 2 == 0:
                gd.rectangle([gx * cell, gy * cell, (gx + 1) * cell, (gy + 1) * cell],
                             fill=(255, 255, 255, alpha))
    img.alpha_composite(grid)


def lens_mask(size, r, d):
    """两圆交集 -> 透镜形（两端尖），即叶子轮廓。"""
    m1 = Image.new('L', size, 0)
    ImageDraw.Draw(m1).ellipse([size[0] / 2 - d - r, size[1] / 2 - r,
                                size[0] / 2 - d + r, size[1] / 2 + r], fill=255)
    m2 = Image.new('L', size, 0)
    ImageDraw.Draw(m2).ellipse([size[0] / 2 + d - r, size[1] / 2 - r,
                                size[0] / 2 + d + r, size[1] / 2 + r], fill=255)
    return Image.composite(m1, Image.new('L', size, 0), m2)


def leaf_layer():
    box = (int(S * 1.25), int(S * 1.25))
    r = S * LEAF_R
    d = S * LEAF_D
    mask = lens_mask(box, r, d)

    tip = box[1] / 2 + math.sqrt(r * r - d * d)
    stem = Image.new('L', box, 0)
    sd = ImageDraw.Draw(stem)
    sd.line([(box[0] / 2, tip - S * 0.02), (box[0] / 2, tip + S * 0.085)],
            fill=255, width=int(S * 0.024))
    rad = S * 0.012
    sd.ellipse([box[0] / 2 - rad, tip + S * 0.085 - rad,
                box[0] / 2 + rad, tip + S * 0.085 + rad], fill=255)
    mask = Image.composite(Image.new('L', box, 255), mask, stem)
    mask = mask.rotate(LEAF_TILT, resample=Image.BICUBIC, center=(box[0] / 2, box[1] / 2))
    return mask, box


def draw_leaf(img, mask, box):
    """投影 + 青柠色叶子本体。"""
    off_x = (S - box[0]) / 2
    off_y = (S - box[1]) / 2 - S * 0.012

    shadow = Image.new('RGBA', box, (0, 0, 0, 0))
    shadow.putalpha(mask.point(lambda v: int(v * 0.5)))
    layer = Image.new('RGBA', (S, S), (0, 0, 0, 0))
    layer.paste(shadow, (int(off_x + S * 0.010), int(off_y + S * 0.016)), shadow)
    img.alpha_composite(layer.filter(ImageFilter.GaussianBlur(S * 0.02)))

    solid = Image.new('RGBA', box, ACCENT + (255,))
    solid.putalpha(mask)
    img.alpha_composite(solid, (int(off_x), int(off_y)))


def add_ring(img, radius=0.404, width=0.019, segments=44, duty=0.46):
    """蚁行线圆环：等分短弧，模拟选区边界。"""
    layer = Image.new('RGBA', (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    c = S / 2
    step = 360.0 / segments
    for i in range(segments):
        d.arc([c - radius * S, c - radius * S, c + radius * S, c + radius * S],
              start=i * step, end=i * step + step * duty,
              fill=ACCENT + (235,), width=int(width * S))
    img.alpha_composite(layer)


def build(variant):
    img = background()
    add_grid(img)
    mask, box = leaf_layer()
    draw_leaf(img, mask, box)
    if variant == 'ring':
        add_ring(img)
    return img.resize((OUT_SIZE, OUT_SIZE), Image.LANCZOS)


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    pick = 'ring' if len(sys.argv) > 1 and sys.argv[1] == 'ring' else 'grid'
    previews = {'grid': 'icon-option-a.png', 'ring': 'icon-option-b.png'}
    for v, name in previews.items():
        build(v).resize((512, 512), Image.LANCZOS).save(
            os.path.join(root, 'docs', name), optimize=True)
        print('preview docs/' + name)

    icon = build(pick)
    for rel in ('AppScope/resources/base/media/app_icon.png',
                'entry/src/main/resources/base/media/app_icon.png'):
        path = os.path.join(root, *rel.split('/'))
        icon.save(path, optimize=True)
        print('wrote', path, '(variant ' + pick + ')')


if __name__ == '__main__':
    main()
