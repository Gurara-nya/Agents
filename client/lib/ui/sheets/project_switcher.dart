import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import 'file_finder_sheet.dart';
import 'host_management.dart';
import 'project_sheet.dart';
import 'sheet.dart';

enum _Action { select, open, create, files, host }

Future<void> showProjectSwitcher(BuildContext context) async {
  final app = AppScope.read(context);
  final choice = await showAdaptiveSheet<(_Action, String?)>(
    context,
    maxWidth: 550,
    builder: (_) => _ProjectSwitcher(app: app),
  );
  if (!context.mounted || choice == null || !app.connected) return;
  switch (choice) {
    case (_Action.select, final id?):
      app.selectProject(id);
    case (_Action.open, _):
      await showProjectSheet(context, initialTab: ProjectSheetTab.open);
    case (_Action.create, _):
      await showProjectSheet(context, initialTab: ProjectSheetTab.create);
    case (_Action.files, _):
      await showFileFinder(context, projectId: app.projectId);
    case (_Action.host, _):
      await showHostManagement(context, app);
    default:
      break;
  }
}

class _ProjectSwitcher extends StatefulWidget {
  const _ProjectSwitcher({required this.app});

  final AppController app;

  @override
  State<_ProjectSwitcher> createState() => _ProjectSwitcherState();
}

class _ProjectSwitcherState extends State<_ProjectSwitcher> {
  String _query = '';

  void _choose(_Action action, [String? id]) => Navigator.of(context).pop((action, id));

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final colors = context.colors;
    return SizedBox(
      width: double.infinity,
      height: 510,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: ListenableBuilder(
          listenable: Listenable.merge([app, app.roomsTick, app.presenceTick, app.offline]),
          builder: (context, _) {
            final visible = <(Project, int)>[
              for (final project in app.projects)
                if (project.name.toLowerCase().contains(_query) || project.path.toLowerCase().contains(_query))
                  (project, app.activeRoomCount(project)),
            ]..sort((a, b) {
                final priority = (b.$2 > 0 ? 1 : 0) - (a.$2 > 0 ? 1 : 0);
                return priority == 0 ? a.$1.name.compareTo(b.$1.name) : priority;
              });
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: Text('切换项目', style: context.textStyles.titleLarge)),
                    IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).pop()),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('project-switch-search'),
                  decoration: const InputDecoration(
                    isDense: true,
                    prefixIcon: Icon(Icons.search_rounded),
                    hintText: '搜索项目名称或路径',
                  ),
                  onChanged: (text) => setState(() => _query = text.trim().toLowerCase()),
                  onSubmitted: (_) {
                    if (visible.length == 1) _choose(_Action.select, visible.single.$1.id);
                  },
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: visible.isEmpty
                      ? Center(child: Text(_query.isEmpty ? '还没有项目' : '没有匹配的项目'))
                      : ListView.builder(
                          itemCount: visible.length,
                          itemBuilder: (context, index) {
                            final (project, active) = visible[index];
                            final selected = app.projectId == project.id;
                            return Material(
                              type: MaterialType.transparency,
                              child: ListTile(
                                selected: selected,
                                leading: Icon(selected ? Icons.check_rounded : Icons.folder_outlined),
                                title: Text(project.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                subtitle: Text(project.path, maxLines: 1, overflow: TextOverflow.ellipsis),
                                trailing: active > 0 ? Tag('$active 桌进行中', color: colors.accent) : null,
                                onTap: () => _choose(_Action.select, project.id),
                              ),
                            );
                          },
                        ),
                ),
                if (MediaQuery.viewInsetsOf(context).bottom == 0)
                  Wrap(
                    spacing: 6,
                    children: [
                      TextButton(onPressed: () => _choose(_Action.open), child: const Text('打开项目…')),
                      TextButton(onPressed: () => _choose(_Action.create), child: const Text('新建项目…')),
                      if (app.projectId != null)
                        TextButton(onPressed: () => _choose(_Action.files), child: const Text('浏览项目文件…')),
                      if (app.remote != null)
                        TextButton(onPressed: () => _choose(_Action.host), child: const Text('主机管理…')),
                    ],
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}
