import { curves } from '@kit.ArkUI';
import { hdsEffect } from '@kit.UIDesignKit';

/**
 * 带按压反馈的按钮：按压白色光晕（hdsEffect.pressShadow）+ 弹性缩放（springCurve），
 * 近似底部页签沉浸光感的手感。
 * 说明：官方沉浸光感（uiMaterial 的 lightEffect/interactive）仅在 Navigation 标题栏
 * 与底部 TabBar 生效，内容区按钮无法使用，故用本组件近似。
 */
@Component
export struct BouncyButton {
  /** 按钮文字，btnShowLabel 为 false 时不显示 */
  btnLabel: ResourceStr = '';
  /** 是否显示文字（纯图标按钮设为 false） */
  btnShowLabel: boolean = true;
  /** SymbolGlyph 图标资源，不传则不显示 */
  btnSymbol: Resource | undefined = undefined;
  /** 图标字号 / 加载圈大小 */
  btnSymbolSize: number = 20;
  /** 为 true 时用 LoadingProgress 替代图标 */
  btnLoading: boolean = false;
  btnType: ButtonType = ButtonType.Capsule;
  btnWidth: Length = '100%';
  btnHeight: Length = 48;
  /** 主轴权重，0 表示不参与权重分配 */
  btnLayoutWeight: number = 0;
  btnMargin: Margin = { top: 0, right: 0, bottom: 0, left: 0 };
  btnFontSize: number = 16;
  btnFontWeight: FontWeight = FontWeight.Medium;
  btnFontColor: ResourceColor = $r('app.color.color_on_accent');
  btnBgColor: ResourceColor = $r('app.color.color_accent');
  btnEnabled: boolean = true;
  btnId: string = '';
  /** 点击回调 */
  onTapped: () => void = (): void => {};

  @State private pressed: boolean = false;

  private setPressed(down: boolean): void {
    if (this.pressed === down) {
      return;
    }
    this.getUIContext().animateTo({
      // 按下快收（高阻尼），松手欠阻尼回弹（Q 弹）
      curve: down ? curves.springCurve(0, 1, 420, 30) : curves.springCurve(0, 1, 260, 14)
    }, () => {
      this.pressed = down;
    });
  }

  build() {
    Button({ type: this.btnType, stateEffect: false }) {
      Row({ space: 10 }) {
        if (this.btnLoading) {
          LoadingProgress().width(this.btnSymbolSize).height(this.btnSymbolSize).color(this.btnFontColor)
        } else if (this.btnSymbol !== undefined) {
          SymbolGlyph(this.btnSymbol).fontSize(this.btnSymbolSize).fontColor([this.btnFontColor])
        }
        if (this.btnShowLabel) {
          Text(this.btnLabel)
            .fontSize(this.btnFontSize)
            .fontWeight(this.btnFontWeight)
            .fontColor(this.btnFontColor)
        }
      }
    }
    .id(this.btnId)
    .visualEffect(new hdsEffect.HdsEffectBuilder()
      .pressShadow(this.pressed ? hdsEffect.PressShadowType.BLEND_WHITE : hdsEffect.PressShadowType.NONE)
      .buildEffect())
    .scale(this.pressed ? { x: 0.96, y: 0.96 } : { x: 1, y: 1 })
    .width(this.btnWidth)
    .height(this.btnHeight)
    .layoutWeight(this.btnLayoutWeight)
    .margin(this.btnMargin)
    .fontColor(this.btnFontColor)
    .backgroundColor(this.btnBgColor)
    .enabled(this.btnEnabled)
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.setPressed(true);
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.setPressed(false);
      }
    })
    .onClick(() => { this.onTapped(); })
  }
}
