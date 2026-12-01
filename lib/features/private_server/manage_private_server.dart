import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:jwt_decoder/jwt_decoder.dart';
import 'package:lantern/core/common/common.dart';
import 'package:lantern/core/models/available_servers.dart';
import 'package:lantern/core/models/private_server.dart';
import 'package:lantern/core/widgets/empty_state.dart';
import 'package:lantern/core/widgets/info_row.dart';
import 'package:lantern/features/helpers/personal_proxies_tab.dart';
import 'package:lantern/features/helpers/provider/helpers_notifier.dart';
import 'package:lantern/features/private_server/provider/manage_server_notifier.dart';
import 'package:lantern/features/private_server/provider/private_server_notifier.dart';
import 'package:lantern/features/vpn/provider/available_servers_notifier.dart';

@RoutePage(name: 'ManagePrivateServer')
class ManagePrivateServer extends StatefulHookConsumerWidget {
  const ManagePrivateServer({super.key});

  @override
  ConsumerState<ManagePrivateServer> createState() =>
      _ManagePrivateServerState();
}

class _ManagePrivateServerState extends ConsumerState<ManagePrivateServer> {
  TextTheme? textTheme;

  /// Cache of generated access keys keyed by server tag.
  /// Avoids redundant API calls when the user taps share on the same server.
  final Map<String, String> _accessKeyCache = {};

  @override
  Widget build(BuildContext context) {
    textTheme = Theme.of(context).textTheme;
    final serversAsync = ref.watch(availableServersProvider);
    // The tab stays while helper invites are available, empty or not, and
    // while there is something left to manage after they stop being.
    // Not in the TV shell, where the invite flow has no entry points.
    final showProxies =
        ref.watch(personalProxiesTabVisibleProvider) &&
        !PlatformUtils.tvShellEnabled;

    // Personal proxies come from the helpers engine, not the server list,
    // so their tab stays usable while the list loads or fails.
    Widget servers(Widget Function(List<Server> all) data) => serversAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (err, st) => Center(child: Text(err.toString())),
      data: (s) => data(s.userServers),
    );

    return BaseScreen(
      title: 'manage_private_locations'.i18n,
      body: DefaultTabController(
        length: showProxies ? 3 : 2,
        child: Column(
          children: [
            SizedBox(
              height: 35.h,
              child: TabBar(
                indicatorSize: TabBarIndicatorSize.tab,
                splashBorderRadius: BorderRadius.circular(40),
                labelColor: context.actionTabbarSelectedText,
                dividerHeight: 0,
                unselectedLabelColor: context.actionTabbarDisabledText,
                labelStyle: textTheme!.titleSmall,
                indicator: BoxDecoration(
                  color: context.actionTabbarBg,
                  borderRadius: BorderRadius.circular(40),
                  shape: BoxShape.rectangle,
                  border: Border.all(
                      color: context.actionTabbarBorder, width: 1),
                ),
                tabs: [
                  Tab(child: _TabLabel('my_servers'.i18n)),
                  Tab(child: _TabLabel('joined_servers'.i18n)),
                  if (showProxies)
                    Tab(
                      key: const Key('manage.personal_proxies_tab'),
                      child: _TabLabel('personal_proxies_tab'.i18n),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            DividerSpace(padding: EdgeInsets.zero),
            Expanded(
              child: TabBarView(
                children: [
                  servers(
                    (all) => buildMyServer(
                      all
                          .where((s) => s.credentials?.isJoined != true)
                          .toList(),
                    ),
                  ),
                  servers((all) {
                    final joined = all
                        .where((s) => s.credentials?.isJoined == true)
                        .toList();
                    if (joined.isEmpty) {
                      return EmptyState(
                        key: const Key('manage.joined.empty'),
                        icon: AppImagePaths.joinServer,
                        title: 'manage_empty_joined_title'.i18n,
                        body: 'manage_empty_joined_body'.i18n,
                        buttonLabel: 'join_a_private_server'.i18n,
                        onPressed: () => context.pushRoute(JoinPrivateServer()),
                      );
                    }
                    return Padding(
                      padding: const EdgeInsets.only(top: defaultSize),
                      child: _buildListView(joined, showShareAccessKey: false),
                    );
                  }),
                  if (showProxies) const PersonalProxiesTab(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget buildMyServer(List<Server> myServers) {
    if (myServers.isEmpty) {
      return EmptyState(
        key: const Key('manage.my_server.empty'),
        icon: AppImagePaths.server,
        title: 'manage_empty_my_server_title'.i18n,
        body: 'manage_empty_my_server_body'.i18n,
        buttonLabel: 'setup_a_private_server'.i18n,
        onPressed: () => context.pushRoute(PrivateServerSetup()),
      );
    }
    return Column(
      children: <Widget>[
        const SizedBox(height: 8),
        InfoRow(
          text: 'access_key_expiration'.i18n,
        ),
        const SizedBox(height: 8),
        Expanded(
          child: _buildListView(
            myServers,
            showShareAccessKey: true,
          ),
        ),
      ],
    );
  }

  Widget _buildListView(
    List<Server> myServers, {
    required bool showShareAccessKey,
  }) {
    return ListView.builder(
      padding: EdgeInsets.zero,
      itemCount: myServers.length,
      itemBuilder: (context, index) {
        final item = myServers[index];
        return AppCard(
          margin: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppTile(
                label: item.tag,
                subtitle: Text(item.location.city),
                icon: Flag(countryCode: item.location.countryCode),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    IconButton(
                      icon: Icon(Icons.delete_outline,
                          color: context.textPrimary),
                      iconSize: 24,
                      onPressed: () => showDeleteDialog(item.tag),
                    ),
                  ],
                ),
              ),
              if (showShareAccessKey) ...{
                SizedBox(height: 8),
                SecondaryButton(
                  icon: AppImagePaths.share,
                  foregroundColor: context.actionTonalText,
                  label: 'share_access_key'.i18n,
                  bgColor: context.actionTonalBg,
                  onPressed: () => onTapShareAccessKey(item),
                ),
                SizedBox(height: 8),
              }
            ],
          ),
        );
      },
    );
  }

  void onTapShareAccessKey(Server server) {
    final credential = server.credentials;
    if (credential == null || credential.accessToken.isEmpty) {
      appLogger.error('No access token for tag: ${server.tag}');
      AppDialog.errorDialog(
        context: context,
        title: 'error'.i18n,
        content: 'access_token_missing'.i18n,
      );
      return;
    }

    final privateServer = PrivateServer(
      serverName: server.tag,
      externalIp: server.serverIP,
      port: credential.port,
      accessToken: credential.accessToken,
      serverLocationName: server.location.city,
      serverCountryCode: server.location.countryCode,
      protocol: server.type,
      isJoined: credential.isJoined,
    );
    final cachedKey = _accessKeyCache[server.tag];
    if (cachedKey != null) {
      appLogger.info('Reusing cached access key for tag: ${server.tag}');
      try {
        final tokenData = JwtDecoder.decode(cachedKey);
        sharePrivateAccessKey(privateServer, tokenData);
        return;
      } catch (e) {
        appLogger.warning(
            'Cached access key invalid for tag: ${server.tag}, regenerating');
        _accessKeyCache.remove(server.tag);
      }
    }

    showShareAccessKeyDialog(privateServer);
  }

  void showShareAccessKeyDialog(PrivateServer server) {
    final inviteNameController = TextEditingController();
    AppDialog.customDialog(
        context: context,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(height: 16),
            Text(
              'set_server_alias'.i18n,
              style: textTheme!.headlineMedium,
            ),
            SizedBox(height: defaultSize),
            Text(
              'this_name_pre_filled'.i18n,
              style: textTheme!.bodyMedium,
            ),
            SizedBox(height: size24),
            AppTextField(
              label: 'server_alias'.i18n,
              prefixIcon: AppImagePaths.server,
              controller: inviteNameController,
              hintText: '',
            )
          ],
        ),
        action: [
          AppTextButton(
            label: 'cancel'.i18n,
            textColor: context.textDisabled,
            onPressed: () {
              appRouter.pop();
            },
          ),
          AppTextButton(
            label: 'generate_access_key'.i18n,
            onPressed: () {
              generateAccessKey(server, inviteNameController.text.trim());
              appRouter.pop();
            },
          )
        ]);
  }

  Future<void> generateAccessKey(
      PrivateServer server, String inviteName) async {
    if (inviteName.isEmpty) {
      context.showSnackBar('server_alias_cannot_be_empty'.i18n);
      return;
    }
    context.showLoadingDialog();
    final result = await ref
        .read(privateServerProvider.notifier)
        .inviteToServerManagerInstance(
            server.externalIp, server.port, server.accessToken, inviteName);

    result.fold(
      (failure) {
        context.hideLoadingDialog();
        AppDialog.errorDialog(
          context: context,
          title: 'error'.i18n,
          content: failure.localizedErrorMessage,
        );
      },
      (accessKey) {
        context.hideLoadingDialog();
        _accessKeyCache[server.serverName] = accessKey;
        appLogger
            .info('Access key generated and cached for: ${server.serverName}');
        final tokenData = JwtDecoder.decode(accessKey);
        sharePrivateAccessKey(server, tokenData);
      },
    );
  }

  void showRenameDialog(String serverName) {
    final textController = TextEditingController();
    AppDialog.customDialog(
      context: context,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(height: 16),
          Text(
            'rename_server'.i18n,
            style: textTheme!.titleLarge,
          ),
          SizedBox(height: 16),
          AppTextField(
            label: 'server_name'.i18n,
            onChanged: (value) {},
            controller: textController,
            prefixIcon: AppImagePaths.server,
            hintText: serverName,
          ),
          SizedBox(height: 16),
        ],
      ),
      action: [
        AppTextButton(
          label: 'cancel',
          textColor: context.textDisabled,
          onPressed: () {
            appRouter.pop();
          },
        ),
        AppTextButton(
          label: 'rename',
          onPressed: () {
            appRouter.pop();
            onRename(serverName, textController.text.trim());
          },
        ),
      ],
    );
  }

  void showDeleteDialog(String serverName) {
    AppDialog.customDialog(
      context: context,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(height: 16),
          AppImage(
            path: AppImagePaths.delete,
            height: 40,
          ),
          Text(
            'remove_server_?'.i18n,
            style: textTheme!.titleLarge,
          ),
          SizedBox(height: 16),
          Text('remove_server_message'.i18n.fill([serverName])),
          SizedBox(height: 16),
        ],
      ),
      action: [
        AppTextButton(
          label: 'cancel'.i18n,
          textColor: context.textDisabled,
          onPressed: () {
            appRouter.pop();
          },
        ),
        AppTextButton(
          label: 'remove'.i18n,
          textColor: AppColors.red7,
          onPressed: () {
            appRouter.pop();
            onDelete(serverName);
          },
        ),
      ],
    );
  }

  void onRename(String serverName, String newName) async {
    if (newName.isEmpty) return;
    context.showLoadingDialog();
    final res = await ref
        .read(manageServerProvider.notifier)
        .renameServer(serverName, newName);
    if (!mounted) return;
    context.hideLoadingDialog();
    res.fold(
      (failure) => context.showSnackBarError(failure.localizedErrorMessage),
      (r) {
        appLogger.info('Server renamed: $serverName to $newName');
      },
    );
  }

  Future<void> onDelete(String serverName) async {
    context.showLoadingDialog();
    final res =
        await ref.read(manageServerProvider.notifier).deleteServer(serverName);
    if (!mounted) return;
    context.hideLoadingDialog();
    res.fold(
      (failure) => context.showSnackBarError(failure.localizedErrorMessage),
      (r) {
        appLogger.info('Server deleted: $serverName');
      },
    );
  }
}

/// A tab's label on one line, shrunk to fit when three tabs leave it too
/// little width: the bar's fixed height has no room for a second line.
class _TabLabel extends StatelessWidget {
  const _TabLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(text, maxLines: 1, softWrap: false),
      );
}
