import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { image } from '@kit.ImageKit';
import { preferences } from '@kit.ArkData';
import { AppKeys } from '../common/Constants';
import { SegUtil } from '../utils/SegUtil';

@Entry
@Component
struct IndexPage {
  @State private privacyAccepted: boolean = false;
  @State private privacyReady: boolean = false;
  @State private showPrivacy: boolean = false;
  @State private busy: boolean = false;
  @StorageLink('safeTop') private safeTop: number = 0;
  @StorageLink('safeBottom') private safeBottom: number = 0;
  @StorageLink('safeLeft') private safeLeft: number = 0;
  @StorageLink('safeRight') private safeRight: number = 0;
  private store: preferences.Preferences | undefined = undefined;
  private alive: boolean = false;

  aboutToAppear(): void {
    this.alive = true;
    this.loadPrivacy();
  }

  onPageShow(): void {
    this.alive = true;
    this.busy = false;
  }

  aboutToDisappear(): void {
    this.alive = false;
  }

  private async loadPrivacy(): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      this.privacyReady = true;
      return;
    }
    try {
      const store = await preferences.getPreferences(context, 'cutout_privacy');
      const accepted = await store.get('accepted', false);
      if (this.alive) {
        this.store = store;
        this.privacyAccepted = accepted === true;
      }
    } catch (err) {
      console.warn('[IndexPage] privacy preference unavailable');
    } finally {
      if (this.alive) {
        this.privacyReady = true;
      }
    }
  }

  private requestImage(): void {
    if (this.busy || !this.privacyReady) {
      return;
    }
    if (!this.privacyAccepted) {
      this.showPrivacy = true;
      return;
    }
    this.openImage();
  }

  private async acceptPrivacy(): Promise<void> {
    this.privacyAccepted = true;
    this.showPrivacy = false;
    try {
      if (this.store) {
        await this.store.put('accepted', true);
        await this.store.flush();
      }
    } catch (err) {
      console.warn('[IndexPage] privacy preference not persisted');
    }
    if (this.alive) {
      this.openImage();
    }
  }

  private async openImage(): Promise<void> {
    if (this.busy || !this.privacyAccepted) {
      return;
    }
    this.busy = true;
    let pm: image.PixelMap | undefined = undefined;
    let handedOff: boolean = false;
    try {
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      options.maxSelectNumber = 1;
      const result = await new photoAccessHelper.PhotoViewPicker().select(options);
      if (!this.alive || result.photoUris.length === 0) {
        return;
      }
      pm = await SegUtil.decodeFromUri(result.photoUris[0]);
      if (!pm || !this.alive) {
        return;
      }
      AppStorage.setOrCreate<image.PixelMap>(AppKeys.PENDING_IMAGE, pm);
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/EditorPage' });
      handedOff = true;
    } catch (err) {
      console.error('[IndexPage] image import failed');
      if (this.alive) {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.toast_pick_failed'), duration: 2000 });
      }
    } finally {
      if (pm && !handedOff) {
        AppStorage.delete(AppKeys.PENDING_IMAGE);
        pm.release();
      }
      if (this.alive) {
        this.busy = false;
      }
    }
  }

  build() {
    Stack() {
      Scroll() {
        Column({ space: 0 }) {
          Row({ space: 10 }) {
            SymbolGlyph($r('sys.symbol.crop'))
              .fontSize(25)
              .fontColor([$r('app.color.color_accent')])
            Text($r('app.string.page_main_title'))
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.color_text_primary'))
            Blank()
            Text($r('app.string.home_local_badge'))
              .fontSize(11)
              .fontColor($r('app.color.color_accent'))
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor($r('app.color.color_accent_soft'))
              .borderRadius(20)
          }
          .width('100%')
          .height(52)
          .margin({ bottom: 26 })

          Text($r('app.string.home_headline'))
            .fontSize(38)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.color_text_primary'))
            .lineHeight(48)
            .width('100%')
          Text($r('app.string.home_intro'))
            .fontSize(14)
            .fontColor($r('app.color.color_text_secondary'))
            .lineHeight(23)
            .width('100%')
            .margin({ top: 14, bottom: 20 })
          Image($r('app.media.cutout_hero'))
            .width('100%')
            .aspectRatio(1.66)
            .objectFit(ImageFit.Contain)
            .accessibilityText($r('app.string.home_hero_description'))
          Row() {
            Text($r('app.string.home_before'))
              .fontSize(11)
              .fontColor($r('app.color.color_text_secondary'))
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
            Text($r('app.string.home_after'))
              .fontSize(11)
              .fontColor($r('app.color.color_accent'))
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
          }
          .width('100%')
          .margin({ top: 8, bottom: 26 })

          Button({ type: ButtonType.Capsule }) {
            Row({ space: 10 }) {
              if (this.busy) {
                LoadingProgress().width(22).height(22).color($r('app.color.color_bg_page'))
              } else {
                SymbolGlyph($r('sys.symbol.plus')).fontSize(21).fontColor([$r('app.color.color_bg_page')])
              }
              Text(this.busy ? $r('app.string.home_opening') : $r('app.string.btn_pick_image'))
                .fontSize(17)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.color_bg_page'))
            }
          }
          .id('importImageButton')
          .width('100%')
          .height(56)
          .backgroundColor($r('app.color.color_accent'))
          .enabled(!this.busy && this.privacyReady)
          .onClick(() => { this.requestImage(); })

          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.lock')).fontSize(11).fontColor([$r('app.color.color_text_secondary')])
            Text($r('app.string.home_privacy_note'))
              .fontSize(11)
              .fontColor($r('app.color.color_text_secondary'))
          }
          .margin({ top: 24, bottom: 20 })
        }
        .width('100%')
        .constraintSize({ maxWidth: 560 })
        .padding({ left: 26, right: 26 })
      }
      .scrollBar(BarState.Off)
      .width('100%')
      .height('100%')
      .padding({ top: this.safeTop, bottom: this.safeBottom, left: this.safeLeft, right: this.safeRight })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.color_bg_page'))
    .bindSheet($$this.showPrivacy, this.privacyPanel(), {
      height: SheetSize.FIT_CONTENT,
      dragBar: true,
      showClose: true,
      backgroundColor: $r('app.color.color_bg_card')
    })
  }

  @Builder
  private privacyPanel() {
    Column({ space: 16 }) {
      SymbolGlyph($r('sys.symbol.lock')).fontSize(30).fontColor([$r('app.color.color_accent')])
      Text($r('app.string.privacy_title'))
        .fontSize(22)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.color_text_primary'))
      Text($r('app.string.privacy_body'))
        .fontSize(14)
        .lineHeight(24)
        .fontColor($r('app.color.color_text_secondary'))
      Button($r('app.string.btn_agree'), { type: ButtonType.Capsule })
        .id('acceptPrivacyButton')
        .height(52)
        .width('100%')
        .fontSize(16)
        .fontColor($r('app.color.color_bg_page'))
        .backgroundColor($r('app.color.color_accent'))
        .onClick(() => { this.acceptPrivacy(); })
      Button($r('app.string.btn_cancel'))
        .height(40)
        .width('100%')
        .backgroundColor(Color.Transparent)
        .fontColor($r('app.color.color_text_secondary'))
        .onClick(() => { this.showPrivacy = false; })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 26, right: 26, top: 22, bottom: 24 })
  }
}
