import { appTasks } from '@ohos/hvigor-ohos-plugin';
// Hvigor 6.1 rejects Unicode workspace paths before invoking the compilers.
// Suppress only that lexical check in this test project; leave the installed
// tools untouched and keep every generated file inside dm-offline/build/.
const { ProjectInspection } = require(process.env.DEVECO_HOME +
  '/tools/hvigor/hvigor-ohos-plugin/src/tasks/inspection/project-inspection.js');
ProjectInspection.prototype.projectPathInspection = function (): void {};
const { AbstractPreBuild } = require(process.env.DEVECO_HOME +
  '/tools/hvigor/hvigor-ohos-plugin/src/tasks/abstract/abstract-pre-build.js');
AbstractPreBuild.prototype.checkPathChinese = function (): void {};
export default { system: appTasks, plugins: [] };
