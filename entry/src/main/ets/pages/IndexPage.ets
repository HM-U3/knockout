import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { image } from '@kit.ImageKit';
import { preferences } from '@kit.ArkData';
import { SymbolGlyphModifier, window } from '@kit.ArkUI';
import { bundleManager, common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { HdsTabs, HdsTabsController, hdsMaterial } from '@kit.UIDesignKit';
import { AppKeys } from '../common/Constants';
import { SegUtil } from '../utils/SegUtil';
import { ProjectStore, ProjectSummary } from '../utils/ProjectStore';
import { BouncyButton } from '../components/BouncyButton';

/** 图库列表项：缩略图解码成 PixelMap，直接给 Image 用 */
class GalleryEntry {
  id: string = '';
  name: string = '';
  pm: image.PixelMap | undefined = undefined;
}

@Entry
@Component
struct IndexPage {
  @State private privacyAccepted: boolean = false;
  @State private privacyReady: boolean = false;
  @State private showPrivacy: boolean = false;
  @State private busy: boolean = false;
  @State private galleryItems: GalleryEntry[] = [];
  @State private batchMode: boolean = false;
  @State private selectedIds: string[] = [];
  @State private renameId: string = '';
  @State private renameText: string = '';
  /** 我的页设置：图库布局（grid 大图 / list 列表）、主题（dark/light）、版本号 */
  @State private galleryLayout: string = 'grid';
  @State private themeMode: string = 'dark';
  @State private appVersion: string = '3.0.0';
  /** 我的页查看隐私政策时为只读模式（隐藏「同意并开始」按钮） */
  @State private privacyReadonly: boolean = false;
  /** 作品占用空间的显示文本 */
  @State private storageText: string = '--';
  private settings: preferences.Preferences | undefined = undefined;
  private galleryScroller: Scroller = new Scroller();
  /** 顶部模糊强度随滚动距离增加：停在顶部时第一排保持清晰 */
  @State private galleryBlur: number = 0;
  @StorageLink('safeTop') private safeTop: number = 0;
  @StorageLink('safeBottom') private safeBottom: number = 0;
  @StorageLink('safeLeft') private safeLeft: number = 0;
  @StorageLink('safeRight') private safeRight: number = 0;
  /** 当前 Tab：切主题等配置变化导致页面重建后恢复，不跳回「开始」 */
  @StorageLink('activeTab') private activeTab: number = 1;
  /** 页面重建期间 HdsTabs 初始化会触发 onChange(初始页)，这段时间不写 activeTab，防止覆盖记忆值 */
  private tabRestoring: boolean = false;
  private tabController: HdsTabsController = new HdsTabsController();
  private store: preferences.Preferences | undefined = undefined;
  private alive: boolean = false;
  /** 图库刷新序号：异步解码期间如果有更新的刷新，旧的直接丢弃，避免用旧数据覆盖改名/删除 */
  private gallerySeq: number = 0;

  aboutToAppear(): void {
    this.alive = true;
    this.loadPrivacy();
    this.loadSettings();
    this.loadVersion();
    // 页面重建（例如切换主题）后停留在原 Tab；HdsTabs 的 index 只是初始页
    this.tabRestoring = true;
    setTimeout(() => {
      if (this.alive) {
        this.tabController.changeIndex(this.activeTab);
        setTimeout(() => { this.tabRestoring = false; }, 300);
      }
    }, 60);
  }

  /** 读取「我的」页设置（图库布局、主题），与 EntryAbility 共用 cutout_settings */
  private async loadSettings(): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    try {
      const store = await preferences.getPreferences(context, 'cutout_settings');
      if (!this.alive) {
        return;
      }
      this.settings = store;
      const layout = await store.get('galleryLayout', 'grid');
      const theme = await store.get('theme', 'dark');
      if (!this.alive) {
        return;
      }
      this.galleryLayout = layout === 'list' ? 'list' : 'grid';
      this.themeMode = theme === 'light' ? 'light' : 'dark';
    } catch (err) {
      console.warn('[IndexPage] settings unavailable');
    }
  }

  private saveSetting(key: string, value: string): void {
    if (!this.settings) {
      return;
    }
    this.settings.put(key, value)
      .then(() => this.settings?.flush())
      .catch(() => { console.warn('[IndexPage] setting not persisted'); });
  }

  private async loadVersion(): Promise<void> {
    try {
      const info = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (this.alive && info.versionName.length > 0) {
        this.appVersion = info.versionName;
      }
    } catch (err) {
      console.warn('[IndexPage] version unavailable');
    }
  }

  private setGalleryLayout(layout: string): void {
    if (layout === this.galleryLayout) {
      return;
    }
    this.galleryLayout = layout;
    this.saveSetting('galleryLayout', layout);
  }

  /** 切换深色/浅色：写偏好 + 全局 setColorMode（编辑器共用资源色，自动跟随）+ 系统栏图标 */
  private async applyTheme(theme: string): Promise<void> {
    if (theme === this.themeMode) {
      return;
    }
    this.themeMode = theme;
    this.saveSetting('theme', theme);
    AppStorage.setOrCreate<string>('themeMode', theme);
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    // 应用级切换会重载页面，Tab 位置靠 activeTab + tabRestoring 保护恢复
    context.getApplicationContext().setColorMode(theme === 'light'
      ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
      : ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    try {
      const win = await window.getLastWindow(context);
      const lightIcon = theme !== 'light';
      await win.setWindowSystemBarProperties({
        isStatusBarLightIcon: lightIcon,
        isNavigationBarLightIcon: lightIcon
      });
    } catch (err) {
      console.warn('[IndexPage] system bar icon update failed');
    }
  }

  /** 检查更新：拉起应用市场的本应用详情页 */
  private openMarket(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context) {
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.appdetail',
      uri: 'store://appgallery.huawei.com/app/detail?id=com.cutout.hmos'
    };
    context.startAbility(want).catch(() => {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.toast_open_market_failed'), duration: 2000
      });
    });
  }

  /** 反馈：mailto 拉起邮箱应用 */
  private sendFeedback(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context) {
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData',
      uri: 'mailto:17867857959@163.com'
    };
    context.startAbility(want).catch(() => {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.toast_open_mail_failed'), duration: 2000
      });
    });
  }

  /** 我的页查看隐私政策：复用同一个 bindSheet，只读模式 */
  private openPrivacy(): void {
    this.privacyReadonly = true;
    this.showPrivacy = true;
  }

  /** 作品占用空间：图库每次刷新后同步统计 */
  private refreshStorage(): void {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    const bytes = ProjectStore.usageBytes(context.filesDir);
    if (bytes <= 0) {
      this.storageText = '0 KB';
    } else if (bytes < 1048576) {
      this.storageText = Math.max(1, Math.round(bytes / 1024)) + ' KB';
    } else {
      this.storageText = (bytes / 1048576).toFixed(1) + ' MB';
    }
  }

  private confirmClearAll(): void {
    if (this.galleryItems.length === 0) {
      return;
    }
    AlertDialog.show({
      title: $r('app.string.mine_clear_all'),
      message: $r('app.string.mine_clear_all_msg'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: $r('app.string.btn_cancel'),
        action: () => {}
      },
      secondaryButton: {
        value: $r('app.string.mine_clear_all'),
        fontColor: $r('app.color.color_danger'),
        action: () => { this.clearAllProjects(); }
      }
    });
  }

  private clearAllProjects(): void {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    ProjectStore.clearAll(context.filesDir);
    this.selectedIds = [];
    this.batchMode = false;
    this.refreshGallery();
    this.getUIContext().getPromptAction().showToast({
      message: $r('app.string.toast_cleared'), duration: 2000
    });
  }

  onPageShow(): void {
    this.alive = true;
    this.busy = false;
    this.refreshGallery();
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.releaseGallery();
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
      this.privacyReadonly = false;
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

  /** 重新扫描应用沙箱里的作品，并解码缩略图 */
  private async refreshGallery(): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    this.gallerySeq += 1;
    const seq = this.gallerySeq;
    const summaries: ProjectSummary[] = ProjectStore.list(context.filesDir);
    const items: GalleryEntry[] = [];
    for (let i = 0; i < summaries.length && i < 40; i++) {
      const entry = new GalleryEntry();
      entry.id = summaries[i].id;
      entry.name = summaries[i].name;
      const pm = await ProjectStore.decodeImage(summaries[i].thumbPath);
      if (seq !== this.gallerySeq) {
        // 已经有更新的刷新（例如刚重命名/删除），本次结果作废
        if (pm) {
          pm.release().catch(() => { console.warn('[IndexPage] thumb release failed'); });
        }
        this.releaseEntries(items);
        return;
      }
      entry.pm = pm;
      items.push(entry);
    }
    if (!this.alive || seq !== this.gallerySeq) {
      this.releaseEntries(items);
      return;
    }
    const previous = this.galleryItems;
    this.galleryItems = items;
    if (items.length === 0) {
      this.batchMode = false;
      this.selectedIds = [];
    }
    this.releaseEntries(previous);
    this.refreshStorage();
  }

  private releaseEntries(items: GalleryEntry[]): void {
    for (let i = 0; i < items.length; i++) {
      const pm = items[i].pm;
      if (pm) {
        pm.release().catch(() => { console.warn('[IndexPage] thumb release failed'); });
      }
    }
  }

  private releaseGallery(): void {
    this.releaseEntries(this.galleryItems);
    this.galleryItems = [];
  }

  /** 点击图库作品：带 id 进入编辑器继续编辑 */
  private openProject(id: string): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    AppStorage.setOrCreate<string>(AppKeys.PENDING_PROJECT, id);
    AppStorage.delete(AppKeys.PENDING_IMAGE);
    this.getUIContext().getRouter().pushUrl({ url: 'pages/EditorPage' }).catch(() => {
      console.error('[IndexPage] open project failed');
      this.busy = false;
    });
  }

  private toggleBatch(): void {
    this.batchMode = !this.batchMode;
    this.selectedIds = [];
  }

  private cardTap(id: string): void {
    if (this.batchMode) {
      this.toggleSelect(id);
    } else {
      this.openProject(id);
    }
  }

  private toggleSelectAll(): void {
    if (this.galleryItems.length === 0) {
      return;
    }
    if (this.selectedIds.length === this.galleryItems.length) {
      this.selectedIds = [];
      return;
    }
    const all: string[] = [];
    for (let i = 0; i < this.galleryItems.length; i++) {
      all.push(this.galleryItems[i].id);
    }
    this.selectedIds = all;
  }

  private toggleSelect(id: string): void {
    const next: string[] = [];
    let found = false;
    for (let i = 0; i < this.selectedIds.length; i++) {
      if (this.selectedIds[i] === id) {
        found = true;
      } else {
        next.push(this.selectedIds[i]);
      }
    }
    if (!found) {
      next.push(id);
    }
    this.selectedIds = next;
  }

  /** 卡片右下角「⋮」菜单 */
  private menuFor(id: string): MenuElement[] {
    return [
      {
        value: $r('app.string.gallery_rename'),
        action: () => { this.beginRename(id); }
      },
      {
        value: $r('app.string.gallery_delete'),
        action: () => { this.confirmDelete([id]); }
      }
    ];
  }

  private beginRename(id: string): void {
    for (let i = 0; i < this.galleryItems.length; i++) {
      if (this.galleryItems[i].id === id) {
        this.renameText = this.galleryItems[i].name;
        break;
      }
    }
    animateTo({ duration: 240, curve: Curve.EaseOut }, () => {
      this.renameId = id;
    });
  }

  /** 关闭重命名弹窗：与打开对称，淡出 + 轻微缩小（转场参数写在 transition 上） */
  private closeRename(): void {
    if (this.renameId.length === 0) {
      return;
    }
    animateTo({ duration: 160, curve: Curve.EaseIn }, () => {
      this.renameId = '';
    });
  }

  private confirmRename(): void {
    const context = this.getUIContext().getHostContext();
    const id = this.renameId;
    const name = this.renameText.trim();
    if (!context || id.length === 0 || name.length === 0) {
      return;
    }
    this.closeRename();
    const ok = ProjectStore.rename(context.filesDir, id, name);
    if (!ok) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.toast_project_rename_failed'), duration: 2000
      });
      return;
    }
    // 先在本地更新，名字立刻生效；再异步重扫磁盘
    for (let i = 0; i < this.galleryItems.length; i++) {
      if (this.galleryItems[i].id === id) {
        this.galleryItems[i].name = name;
      }
    }
    this.galleryItems = this.galleryItems.slice();
    this.refreshGallery();
  }

  private confirmDelete(ids: string[]): void {
    if (ids.length === 0) {
      return;
    }
    const targets: string[] = [];
    for (let i = 0; i < ids.length; i++) {
      targets.push(ids[i]);
    }
    AlertDialog.show({
      title: $r('app.string.gallery_delete_title'),
      message: $r('app.string.gallery_delete_msg'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: $r('app.string.btn_cancel'),
        action: () => {}
      },
      secondaryButton: {
        value: $r('app.string.gallery_delete'),
        fontColor: $r('app.color.color_danger'),
        action: () => { this.deleteProjects(targets); }
      }
    });
  }

  private deleteProjects(ids: string[]): void {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    for (let i = 0; i < ids.length; i++) {
      ProjectStore.remove(context.filesDir, ids[i]);
    }
    this.selectedIds = [];
    this.refreshGallery();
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
      HdsTabs({ index: 1, controller: this.tabController, barPosition: BarPosition.End }) {
      TabContent() {
        Column({ space: 0 }) {
          Stack({ alignContent: Alignment.Top }) {
            if (this.galleryItems.length === 0) {
              Column({ space: 10 }) {
                SymbolGlyph($r('sys.symbol.picture'))
                  .fontSize(40)
                  .fontColor([$r('app.color.color_text_disabled')])
                Text($r('app.string.gallery_empty_title'))
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.color_text_primary'))
                Text($r('app.string.gallery_empty_hint'))
                  .fontSize(13)
                  .lineHeight(20)
                  .textAlign(TextAlign.Center)
                  .fontColor($r('app.color.color_text_secondary'))
              }
              .width('100%')
              .height('100%')
              .justifyContent(FlexAlign.Center)
              .padding({ left: 40, right: 40, bottom: this.safeBottom + 90 })
            } else {
              Scroll(this.galleryScroller) {
                Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Start }) {
                  ForEach(this.galleryItems, (item: GalleryEntry) => {
                    if (this.galleryLayout === 'list') {
                      // 列表模式：左缩略图 + 名称 + ⋮，整行点击打开；批量勾选角标在缩略图上
                      Row({ space: 12 }) {
                        Stack({ alignContent: Alignment.TopEnd }) {
                          if (item.pm) {
                            Image(item.pm)
                              .width(56)
                              .height(56)
                              .objectFit(ImageFit.Cover)
                              .borderRadius(12)
                          } else {
                            Column()
                              .width(56)
                              .height(56)
                              .backgroundColor($r('app.color.color_bg_toolbar'))
                              .borderRadius(12)
                          }
                          if (this.batchMode) {
                            Text(this.selectedIds.indexOf(item.id) >= 0 ? '✓' : '')
                              .fontSize(10)
                              .fontColor(this.selectedIds.indexOf(item.id) >= 0
                                ? $r('app.color.color_on_accent') : $r('app.color.color_bg_page'))
                              .width(18)
                              .height(18)
                              .textAlign(TextAlign.Center)
                              .borderRadius(9)
                              .margin(4)
                              .backgroundColor(this.selectedIds.indexOf(item.id) >= 0
                                ? $r('app.color.color_accent') : $r('app.color.color_scrim'))
                              .border({
                                width: 1.5,
                                color: this.selectedIds.indexOf(item.id) >= 0
                                  ? $r('app.color.color_accent') : $r('app.color.color_text_primary')
                              })
                          }
                        }
                        Text(item.name)
                          .layoutWeight(1)
                          .fontSize(15)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .fontColor($r('app.color.color_text_primary'))
                        if (!this.batchMode) {
                          Text('⋮')
                            .fontSize(18)
                            .fontWeight(FontWeight.Bold)
                            .fontColor($r('app.color.color_text_secondary'))
                            .padding({ left: 8, right: 6, top: 2, bottom: 6 })
                            .bindMenu(this.menuFor(item.id))
                        }
                      }
                      .width('100%')
                      .padding(10)
                      .backgroundColor($r('app.color.color_bg_card'))
                      .borderRadius(16)
                      .margin({ bottom: 12 })
                      .onClick(() => { this.cardTap(item.id); })
                    } else {
                    Column({ space: 0 }) {
                      Stack({ alignContent: Alignment.TopEnd }) {
                        if (item.pm) {
                          Image(item.pm)
                            .width('100%')
                            .aspectRatio(1)
                            .objectFit(ImageFit.Cover)
                        } else {
                          Column()
                            .width('100%')
                            .aspectRatio(1)
                            .backgroundColor($r('app.color.color_bg_toolbar'))
                        }
                        if (this.batchMode) {
                          Text(this.selectedIds.indexOf(item.id) >= 0 ? '✓' : '')
                            .fontSize(12)
                            .fontColor(this.selectedIds.indexOf(item.id) >= 0
                              ? $r('app.color.color_on_accent') : $r('app.color.color_bg_page'))
                            .width(22)
                            .height(22)
                            .textAlign(TextAlign.Center)
                            .borderRadius(11)
                            .margin(8)
                            .backgroundColor(this.selectedIds.indexOf(item.id) >= 0
                              ? $r('app.color.color_accent') : $r('app.color.color_scrim'))
                            .border({
                              width: 1.5,
                              color: this.selectedIds.indexOf(item.id) >= 0
                                ? $r('app.color.color_accent') : $r('app.color.color_text_primary')
                            })
                        }
                      }
                      .width('100%')
                      .aspectRatio(1)
                      .onClick(() => { this.cardTap(item.id); })

                      Row({ space: 4 }) {
                        Text(item.name)
                          .layoutWeight(1)
                          .fontSize(13)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .fontColor($r('app.color.color_text_primary'))
                          .onClick(() => { this.cardTap(item.id); })
                        if (!this.batchMode) {
                          Text('⋮')
                            .fontSize(18)
                            .fontWeight(FontWeight.Bold)
                            .fontColor($r('app.color.color_text_secondary'))
                            .padding({ left: 8, right: 6, top: 2, bottom: 6 })
                            .bindMenu(this.menuFor(item.id))
                        }
                      }
                      .width('100%')
                      .height(40)
                      .padding({ left: 10, right: 4 })
                      .backgroundColor($r('app.color.color_bg_toolbar'))
                    }
                    .width('48.4%')
                    .margin({ bottom: 14 })
                    .backgroundColor($r('app.color.color_bg_card'))
                    .borderRadius(16)
                    .clip(true)
                    }
                  }, (item: GalleryEntry) => item.id + '_' + item.name)
                }
                .width('100%')
                .padding({
                  left: 20,
                  right: 20,
                  top: this.safeTop + 72,
                  bottom: this.safeBottom + 120
                })
              }
              .width('100%')
              .height('100%')
              // Scroll 固定高度时，内容不足一屏默认居中；强制从顶部排列
              .align(Alignment.Top)
              .scrollBar(BarState.Off)
              .onDidScroll(() => {
                const y = this.galleryScroller.currentOffset().yOffset;
                // 停在顶部保持 0（第一排清晰）；下滑后模糊加重，上限 64
                const radius = y <= 0 ? 0 : Math.min(64, Math.round(y * 1.6));
                if (radius !== this.galleryBlur) {
                  this.galleryBlur = radius;
                }
              })
              .linearGradientBlur(this.galleryBlur, {
                fractionStops: [[1, 0], [0.85, 0.08], [0.45, 0.18], [0, 0.3]],
                direction: GradientDirection.Bottom
              })
            }

            // 顶部页面色渐变，压暗标题区、保证文字可读（模糊本身由 Scroll 的渐变模糊完成）
            Column()
              .width('100%')
              .height(this.safeTop + 72)
              .linearGradient({
                angle: 180,
                colors: [[$r('app.color.color_gallery_shade_top'), 0], [$r('app.color.color_gallery_shade_mid'), 0.6], [$r('app.color.color_gallery_shade_end'), 1]]
              })

            Row() {
              Text($r('app.string.tab_gallery'))
                .fontSize(28)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.color_text_primary'))
              Blank()
              if (this.galleryItems.length > 0) {
                if (this.batchMode) {
                  Row({ space: 6 }) {
                    Text($r('app.string.gallery_delete'))
                      .fontSize(13)
                      .fontColor(this.selectedIds.length > 0
                        ? $r('app.color.color_danger') : $r('app.color.color_text_disabled'))
                      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                      .onClick(() => {
                        if (this.selectedIds.length > 0) {
                          this.confirmDelete(this.selectedIds);
                        }
                      })
                    Text(this.selectedIds.length === this.galleryItems.length
                      ? $r('app.string.gallery_select_none') : $r('app.string.gallery_select_all'))
                      .fontSize(13)
                      .fontColor($r('app.color.color_link'))
                      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                      .onClick(() => { this.toggleSelectAll(); })
                    Text($r('app.string.gallery_batch_done'))
                      .fontSize(13)
                      .fontColor($r('app.color.color_link'))
                      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                      .onClick(() => { this.toggleBatch(); })
                  }
                } else {
                  Text($r('app.string.gallery_batch'))
                    .fontSize(13)
                    .fontColor($r('app.color.color_link'))
                    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                    .onClick(() => { this.toggleBatch(); })
                }
              }
            }
            .width('100%')
            .height(60)
            .margin({ top: this.safeTop })
            .padding({ left: 26, right: 26 })
          }
          .layoutWeight(1)
          .width('100%')
        }
        .width('100%')
        .height('100%')
        .padding({
          top: 0,
          // 内容一直铺到屏幕底部，从悬浮 Tab 栏背后穿过（栏负责挡住）
          bottom: 0,
          left: this.safeLeft,
          right: this.safeRight
        })
      }
      .tabBar(new BottomTabBarStyle({
        normal: new SymbolGlyphModifier($r('sys.symbol.picture'))
          .fontColor([$r('app.color.color_text_secondary')]),
        selected: new SymbolGlyphModifier($r('sys.symbol.picture'))
          .fontColor([$r('app.color.color_accent')])
      }, $r('app.string.tab_gallery')))

      TabContent() {
        Stack() {
          Scroll() {
            Column({ space: 0 }) {
              Text() {
                Span($r('app.string.home_headline_1'))
                Span('「').fontSize(26)
                Span($r('app.string.home_headline_2'))
                Span('」').fontSize(26)
                Span($r('app.string.home_headline_3'))
              }
                .fontSize(38)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.color_text_primary'))
                .lineHeight(48)
                .width('100%')
                .margin({ top: 24, bottom: 30 })
              Image($r('app.media.cutout_hero'))
                .width('100%')
                .aspectRatio(1.66)
                .objectFit(ImageFit.Contain)
                // 单色素描 SVG：随主题染色（深色青柠 / 浅色深绿），替代不能变色的位图
                .fillColor($r('app.color.color_link'))
                .accessibilityText($r('app.string.home_hero_description'))

              BouncyButton({
                btnLabel: this.busy ? $r('app.string.home_opening') : $r('app.string.btn_pick_image'),
                btnSymbol: $r('sys.symbol.plus'),
                btnSymbolSize: 21,
                btnLoading: this.busy,
                btnWidth: '100%',
                btnHeight: 56,
                btnMargin: { top: 34, right: 0, bottom: 0, left: 0 },
                btnFontSize: 17,
                btnFontColor: $r('app.color.color_bg_page'),
                btnBgColor: $r('app.color.color_accent'),
                btnEnabled: !this.busy && this.privacyReady,
                btnId: 'importImageButton',
                onTapped: () => { this.requestImage(); }
              })
            }
            .width('100%')
            .constraintSize({ maxWidth: 560 })
            .padding({ left: 26, right: 26 })
          }
          .scrollBar(BarState.Off)
          .width('100%')
          .height('100%')
          .padding({
            top: this.safeTop,
            bottom: this.safeBottom + 96,
            left: this.safeLeft,
            right: this.safeRight
          })
        }
        .width('100%')
        .height('100%')
      }
      .tabBar(new BottomTabBarStyle({
        normal: new SymbolGlyphModifier($r('sys.symbol.plus'))
          .fontColor([$r('app.color.color_text_secondary')]),
        selected: new SymbolGlyphModifier($r('sys.symbol.plus'))
          .fontColor([$r('app.color.color_accent')])
      }, $r('app.string.tab_start')))

      TabContent() {
        Scroll() {
          Column({ space: 18 }) {
            Text($r('app.string.tab_mine'))
              .fontSize(28)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.color_text_primary'))
              .width('100%')
              .margin({ top: 8, bottom: 6 })
            this.gallerySettingsGroup()
            this.themeSettingsGroup()
            this.privacySettingsGroup()
            this.aboutGroup()
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: this.safeTop + 24, bottom: this.safeBottom + 120 })
        }
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
        .width('100%')
        .height('100%')
        .padding({ left: this.safeLeft, right: this.safeRight })
      }
      .tabBar(new BottomTabBarStyle({
        normal: new SymbolGlyphModifier($r('sys.symbol.person'))
          .fontColor([$r('app.color.color_text_secondary')]),
        selected: new SymbolGlyphModifier($r('sys.symbol.person'))
          .fontColor([$r('app.color.color_accent')])
      }, $r('app.string.tab_mine')))
    }
    .vertical(false)
    .barOverlap(true)
    .onChange((index: number) => {
      if (!this.tabRestoring) {
        this.activeTab = index;
      }
    })
    .barBackgroundColor(Color.Transparent)
    .barFloatingStyle({
      barBottomMargin: this.safeBottom + 16,
      // 去掉底部默认的黑色渐变蒙版，让 Tab 栏直接透出背后的内容
      gradientMask: {
        maskColor: Color.Transparent,
        maskHeight: 0
      },
      systemMaterialEffect: {
        materialType: hdsMaterial.MaterialType.ADAPTIVE,
        materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
      }
    })
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])

    if (this.renameId.length > 0) {
      Stack({ alignContent: Alignment.Center }) {
        // 蒙版点击层：点卡片以外的空白处取消重命名（与卡片是兄弟节点，互不拦截）
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(Color.Transparent)
          .onClick(() => { this.closeRename(); })
        Column({ space: 14 }) {
          Text($r('app.string.gallery_rename_title'))
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.color_text_primary'))
          TextInput({ text: $$this.renameText, placeholder: $r('app.string.gallery_name_placeholder') })
            .width('100%')
            .height(46)
            .fontSize(15)
            .fontColor($r('app.color.color_text_primary'))
            .placeholderColor($r('app.color.color_text_secondary'))
            .backgroundColor($r('app.color.color_bg_toolbar'))
            .borderRadius(12)
            .padding({ left: 12, right: 12 })
            .maxLength(24)
          Row({ space: 10 }) {
            BouncyButton({
              btnLabel: $r('app.string.btn_cancel'),
              btnHeight: 42,
              btnLayoutWeight: 1,
              btnFontSize: 14,
              btnFontColor: $r('app.color.color_text_secondary'),
              btnBgColor: $r('app.color.color_bg_toolbar'),
              onTapped: () => { this.closeRename(); }
            })
            BouncyButton({
              btnLabel: $r('app.string.gallery_confirm'),
              btnHeight: 42,
              btnLayoutWeight: 1,
              btnFontSize: 14,
              btnFontColor: $r('app.color.color_on_accent'),
              btnBgColor: $r('app.color.color_accent'),
              onTapped: () => { this.confirmRename(); }
            })
          }
          .width('100%')
        }
        .width('84%')
        .padding(22)
        .alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.color_bg_card'))
        .borderRadius(22)
        // 卡片：淡入 + 从 92% 放大到位；退出时淡出 + 略缩小
        .transition(TransitionEffect.asymmetric(
          TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
            .animation({ duration: 240, curve: Curve.EaseOut }),
          TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }))
            .animation({ duration: 160, curve: Curve.EaseIn })
        ))
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.color_scrim'))
      .zIndex(20)
      // 整层（含背景蒙版）透明度渐变，蒙版不再硬切
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }),
        TransitionEffect.OPACITY.animation({ duration: 160, curve: Curve.EaseIn })
      ))
    }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.color_bg_page'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
    .bindSheet($$this.showPrivacy, this.privacyPanel(), {
      height: SheetSize.FIT_CONTENT,
      dragBar: true,
      showClose: true,
      backgroundColor: $r('app.color.color_bg_card')
    })
  }

  @Builder
  private gallerySettingsGroup() {
    Column({ space: 8 }) {
      Text($r('app.string.mine_gallery_group'))
        .fontSize(13)
        .fontColor($r('app.color.color_text_secondary'))
        .width('100%')
        .padding({ left: 6 })
      Column() {
        Row() {
          Text($r('app.string.mine_gallery_layout'))
            .fontSize(15)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          this.layoutSwitcher()
        }
        .width('100%')
        Column()
          .width('100%')
          .height(1)
          .backgroundColor($r('app.color.color_divider'))
          .margin({ top: 14, bottom: 14 })
        Row() {
          Text($r('app.string.mine_storage_usage'))
            .fontSize(15)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          Text(this.storageText)
            .fontSize(14)
            .fontColor($r('app.color.color_text_secondary'))
        }
        .width('100%')
        Column()
          .width('100%')
          .height(1)
          .backgroundColor($r('app.color.color_divider'))
          .margin({ top: 14, bottom: 14 })
        Text($r('app.string.mine_clear_all'))
          .fontSize(15)
          .fontColor(this.galleryItems.length > 0
            ? $r('app.color.color_danger') : $r('app.color.color_text_disabled'))
          .width('100%')
          .onClick(() => { this.confirmClearAll(); })
      }
      .width('100%')
      .padding(16)
      .backgroundColor($r('app.color.color_bg_card'))
      .borderRadius(18)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private layoutSwitcher() {
    Row({ space: 4 }) {
      Text($r('app.string.mine_layout_grid'))
        .fontSize(13)
        .textAlign(TextAlign.Center)
        .fontColor(this.galleryLayout === 'grid'
          ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
        .layoutWeight(1)
        .padding({ top: 7, bottom: 7 })
        .backgroundColor(this.galleryLayout === 'grid' ? $r('app.color.color_accent') : Color.Transparent)
        .borderRadius(9)
        .onClick(() => { this.setGalleryLayout('grid'); })
      Text($r('app.string.mine_layout_list'))
        .fontSize(13)
        .textAlign(TextAlign.Center)
        .fontColor(this.galleryLayout === 'list'
          ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
        .layoutWeight(1)
        .padding({ top: 7, bottom: 7 })
        .backgroundColor(this.galleryLayout === 'list' ? $r('app.color.color_accent') : Color.Transparent)
        .borderRadius(9)
        .onClick(() => { this.setGalleryLayout('list'); })
    }
    .width(140)
    .padding(3)
    .backgroundColor($r('app.color.color_bg_toolbar'))
    .borderRadius(12)
  }

  @Builder
  private themeSettingsGroup() {
    Column({ space: 8 }) {
      Text($r('app.string.mine_theme_group'))
        .fontSize(13)
        .fontColor($r('app.color.color_text_secondary'))
        .width('100%')
        .padding({ left: 6 })
      Row() {
        Text($r('app.string.mine_theme'))
          .fontSize(15)
          .fontColor($r('app.color.color_text_primary'))
        Blank()
        this.themeSwitcher()
      }
      .width('100%')
      .padding(16)
      .backgroundColor($r('app.color.color_bg_card'))
      .borderRadius(18)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private themeSwitcher() {
    Row({ space: 4 }) {
      Text($r('app.string.mine_theme_dark'))
        .fontSize(13)
        .textAlign(TextAlign.Center)
        .fontColor(this.themeMode === 'dark'
          ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
        .layoutWeight(1)
        .padding({ top: 7, bottom: 7 })
        .backgroundColor(this.themeMode === 'dark' ? $r('app.color.color_accent') : Color.Transparent)
        .borderRadius(9)
        .onClick(() => { this.applyTheme('dark'); })
      Text($r('app.string.mine_theme_light'))
        .fontSize(13)
        .textAlign(TextAlign.Center)
        .fontColor(this.themeMode === 'light'
          ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
        .layoutWeight(1)
        .padding({ top: 7, bottom: 7 })
        .backgroundColor(this.themeMode === 'light' ? $r('app.color.color_accent') : Color.Transparent)
        .borderRadius(9)
        .onClick(() => { this.applyTheme('light'); })
    }
    .width(140)
    .padding(3)
    .backgroundColor($r('app.color.color_bg_toolbar'))
    .borderRadius(12)
  }

  @Builder
  private privacySettingsGroup() {
    Column({ space: 8 }) {
      Text($r('app.string.mine_privacy_group'))
        .fontSize(13)
        .fontColor($r('app.color.color_text_secondary'))
        .width('100%')
        .padding({ left: 6 })
      Column() {
        Row() {
          Text($r('app.string.mine_privacy_policy'))
            .fontSize(15)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          Text('›')
            .fontSize(18)
            .fontColor($r('app.color.color_text_secondary'))
        }
        .width('100%')
        .onClick(() => { this.openPrivacy(); })
        Column()
          .width('100%')
          .height(1)
          .backgroundColor($r('app.color.color_divider'))
          .margin({ top: 14, bottom: 14 })
        Row() {
          Text($r('app.string.mine_license'))
            .fontSize(15)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          Text($r('app.string.mine_license_value'))
            .fontSize(13)
            .fontColor($r('app.color.color_text_secondary'))
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .backgroundColor($r('app.color.color_bg_card'))
      .borderRadius(18)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private aboutGroup() {
    Column({ space: 8 }) {
      Text($r('app.string.mine_about_group'))
        .fontSize(13)
        .fontColor($r('app.color.color_text_secondary'))
        .width('100%')
        .padding({ left: 6 })
      Column() {
        Row() {
          Text($r('app.string.mine_version'))
            .fontSize(15)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          Text(this.appVersion)
            .fontSize(14)
            .fontColor($r('app.color.color_text_secondary'))
            .margin({ right: 12 })
          Text($r('app.string.mine_check_update'))
            .fontSize(12)
            .fontColor($r('app.color.color_link'))
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor($r('app.color.color_bg_toolbar'))
            .borderRadius(8)
            .onClick(() => { this.openMarket(); })
        }
        .width('100%')
        Column()
          .width('100%')
          .height(1)
          .backgroundColor($r('app.color.color_divider'))
          .margin({ top: 14, bottom: 14 })
        Row() {
          Text($r('app.string.mine_feedback'))
            .fontSize(15)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          Text('17867857959@163.com')
            .fontSize(14)
            .fontColor($r('app.color.color_link'))
            .onClick(() => { this.sendFeedback(); })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .backgroundColor($r('app.color.color_bg_card'))
      .borderRadius(18)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private privacyPanel() {
    Column({ space: 16 }) {
      SymbolGlyph($r('sys.symbol.lock')).fontSize(30).fontColor([$r('app.color.color_link')])
      Text($r('app.string.privacy_title'))
        .fontSize(22)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.color_text_primary'))
      Text($r('app.string.privacy_body'))
        .fontSize(14)
        .lineHeight(24)
        .fontColor($r('app.color.color_text_secondary'))
      if (!this.privacyReadonly) {
        BouncyButton({
          btnLabel: $r('app.string.btn_agree'),
          btnWidth: '100%',
          btnHeight: 52,
          btnFontSize: 16,
          btnFontColor: $r('app.color.color_bg_page'),
          btnBgColor: $r('app.color.color_accent'),
          btnId: 'acceptPrivacyButton',
          onTapped: () => { this.acceptPrivacy(); }
        })
        BouncyButton({
          btnLabel: $r('app.string.btn_cancel'),
          btnWidth: '100%',
          btnHeight: 40,
          btnFontColor: $r('app.color.color_text_secondary'),
          btnBgColor: Color.Transparent,
          onTapped: () => { this.showPrivacy = false; }
        })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 26, right: 26, top: 22, bottom: 24 })
  }
}
