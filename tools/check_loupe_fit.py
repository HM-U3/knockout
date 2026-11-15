from PIL import Image
import sys

path = sys.argv[1]
im = Image.open(path).convert('RGB')
w, h = im.size
px = im.load()

# 可选：限定搜索区域 x0 y0 x1 y1（避免命中底部工具栏的同色按钮）
if len(sys.argv) >= 6:
    sx0, sy0, sx1, sy1 = [int(v) for v in sys.argv[2:6]]
else:
    sx0, sy0, sx1, sy1 = 0, 0, w, h

# 1) 找放大窗边框（#C9F27B 附近）
def near(c, t, tol=24):
    return abs(c[0]-t[0]) <= tol and abs(c[1]-t[1]) <= tol and abs(c[2]-t[2]) <= tol

BORDER = (201, 242, 123)
xs, ys = [], []
for y in range(sy0, sy1):
    for x in range(sx0, sx1):
        if near(px[x, y], BORDER):
            xs.append(x); ys.append(y)
if not xs:
    print('NO BORDER FOUND')
    sys.exit(0)
bx0, bx1, by0, by1 = min(xs), max(xs), min(ys), max(ys)
print('loupe border bbox', (bx0, by0, bx1, by1), 'size', bx1-bx0+1, by1-by0+1)

# 2) 在窗内找白色笔刷圈（近白、非准星）
cx = (bx0 + bx1) / 2.0
cy = (by0 + by1) / 2.0
inside = []
for y in range(by0, by1 + 1):
    for x in range(bx0, bx1 + 1):
        c = px[x, y]
        if c[0] > 235 and c[1] > 235 and c[2] > 235:
            inside.append((x, y))
if inside:
    ix0 = min(p[0] for p in inside); ix1 = max(p[0] for p in inside)
    iy0 = min(p[1] for p in inside); iy1 = max(p[1] for p in inside)
    print('white pixels bbox', (ix0, iy0, ix1, iy1), '-> w', ix1-ix0+1, 'h', iy1-iy0+1)
    # 十字准星只有 ~12 宽，笔画圈会跨越大部分窗宽
    ring_d = max(ix1-ix0+1, iy1-iy0+1)
    print('window side', bx1-bx0+1, 'ring dia', ring_d, 'ratio %.3f' % (ring_d/(bx1-bx0+1)))
    # 圈是否越界（留 2px 容差）
    print('ring inside:', ix0 > bx0 and ix1 < bx1 and iy0 > by0 and iy1 < by1)
else:
    print('NO WHITE RING')
