import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';

/** One window background and one live set of insets for all pages. */
export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | undefined = undefined;
  private sizeListener: ((size: window.Size) => void) | undefined = undefined;
  private avoidListener: ((options: window.AvoidAreaOptions) => void) | undefined = undefined;
  private immersive: boolean = false;
  /** 用户主题偏好：默认深色（应用原始配色），「我的」页可切浅色 */
  private theme: string = 'dark';

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    // 先设深色避免启动白闪，再按用户偏好纠正
    this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    AppStorage.setOrCreate<string>('themeMode', 'dark');
    this.loadThemePreference();
    this.storeInsets(0, 0, 0, 0);
  }

  private async loadThemePreference(): Promise<void> {
    try {
      const store = await preferences.getPreferences(this.context, 'cutout_settings');
      const saved = await store.get('theme', 'dark');
      this.theme = saved === 'light' ? 'light' : 'dark';
      AppStorage.setOrCreate<string>('themeMode', this.theme);
      this.context.getApplicationContext().setColorMode(this.theme === 'light'
        ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
        : ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      this.refreshBarIcons();
    } catch (err) {
      console.warn('[Cutout] theme preference unavailable');
    }
  }

  /** 只更新系统栏图标颜色（深色背景用浅色图标）；颜色字段不动，避免覆盖沉浸透明设置 */
  private refreshBarIcons(): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    const lightIcon = this.theme !== 'light';
    win.setWindowSystemBarProperties({
      isStatusBarLightIcon: lightIcon,
      isNavigationBarLightIcon: lightIcon
    }).catch(() => { console.warn('[Cutout] system bar icon update failed'); });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.mainWindow = windowStage.getMainWindowSync();
    windowStage.loadContent('pages/IndexPage', (err: BusinessError) => {
      if (err && err.code !== 0) {
        console.error('[Cutout] loadContent failed: ' + err.code);
        return;
      }
      // setWindowBackgroundColor must run AFTER loadContent has succeeded.
      // Calling it immediately after starting loadContent leaves the default white snapshot border.
      this.configureWindow();
    });
  }

  private async configureWindow(): Promise<void> {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    const background = this.context.resourceManager.getColorSync($r('app.color.color_bg_page').id);
    const backgroundHex = '#' + (background >>> 0).toString(16).padStart(8, '0');
    try {
      win.setWindowBackgroundColor(backgroundHex);
    } catch (err) {
      console.warn('[Cutout] window background configuration failed');
    }
    try {
      await win.setWindowLayoutFullScreen(true);
      this.immersive = win.isImmersiveLayout();
    } catch (err) {
      // System-managed safe layout remains usable when immersive layout is unavailable.
      this.immersive = false;
    }
    try {
      // 沉浸式下状态栏必须透明，否则会用纯色盖住铺到状态栏下面的内容
      const barColor = this.immersive ? '#00000000' : backgroundHex;
      await win.setWindowSystemBarProperties({
        statusBarColor: barColor,
        isStatusBarLightIcon: this.theme !== 'light',
        navigationBarColor: barColor,
        isNavigationBarLightIcon: this.theme !== 'light'
      });
    } catch (err) {
      console.warn('[Cutout] system chrome configuration failed');
    }
    if (this.mainWindow !== win) {
      return;
    }
    this.updateWindowMetrics();
    this.sizeListener = (_size: window.Size): void => {
      this.updateWindowMetrics();
    };
    this.avoidListener = (_options: window.AvoidAreaOptions): void => {
      // Read all areas afresh. Maxing against old values would retain portrait insets after rotation.
      this.updateWindowMetrics();
    };
    win.on('windowSizeChange', this.sizeListener);
    win.on('avoidAreaChange', this.avoidListener);
  }

  private updateWindowMetrics(): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    try {
      const ui = win.getUIContext();
      const rect = win.getWindowProperties().windowRect;
      AppStorage.setOrCreate<number>('winW', ui.px2vp(rect.width));
      AppStorage.setOrCreate<number>('winH', ui.px2vp(rect.height));
      this.immersive = win.isImmersiveLayout();
      if (!this.immersive) {
        this.storeInsets(0, 0, 0, 0);
        return;
      }
      const system = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const navigation = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      this.storeInsets(
        ui.px2vp(Math.max(system.topRect.height, cutout.topRect.height, navigation.topRect.height)),
        ui.px2vp(Math.max(system.bottomRect.height, cutout.bottomRect.height, navigation.bottomRect.height)),
        ui.px2vp(Math.max(system.leftRect.width, cutout.leftRect.width, navigation.leftRect.width)),
        ui.px2vp(Math.max(system.rightRect.width, cutout.rightRect.width, navigation.rightRect.width))
      );
    } catch (err) {
      console.warn('[Cutout] window metrics unavailable; retain last valid insets');
    }
  }

  private storeInsets(top: number, bottom: number, left: number, right: number): void {
    AppStorage.setOrCreate<number>('safeTop', top);
    AppStorage.setOrCreate<number>('safeBottom', bottom);
    AppStorage.setOrCreate<number>('safeLeft', left);
    AppStorage.setOrCreate<number>('safeRight', right);
  }

  onWindowStageDestroy(): void {
    const win = this.mainWindow;
    this.mainWindow = undefined;
    if (win) {
      if (this.sizeListener) {
        win.off('windowSizeChange', this.sizeListener);
      }
      if (this.avoidListener) {
        win.off('avoidAreaChange', this.avoidListener);
      }
    }
    this.sizeListener = undefined;
    this.avoidListener = undefined;
  }
}
