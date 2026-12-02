import { UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import probe from 'libdm_ohos_test.so';

export default class TestAbility extends UIAbility {
  onCreate(want: Want): void {
    const testCase = want.parameters?.testCase as string || 'release-api';
    const runId = want.parameters?.runId as string || 'manual';
    hilog.info(0, 'DmOhosTest', 'BEGIN %{public}s %{public}s', runId, testCase);
    probe.run(testCase, this.context.cacheDir).then((code: number) => {
      hilog.info(0, 'DmOhosTest', 'END %{public}s %{public}s exit=%{public}d', runId, testCase, code);
    }).catch(() => { hilog.error(0, 'DmOhosTest', 'ERROR %{public}s %{public}s', runId, testCase); });
  }
  onWindowStageCreate(stage: window.WindowStage): void { stage.loadContent('pages/Index'); }
}
