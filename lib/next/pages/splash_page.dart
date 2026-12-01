import 'package:flutter/material.dart' hide Text;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../session.dart';
import '../text.dart';

/// 启动页：短暂检查登录状态。
class SplashPage extends ConsumerWidget {
  const SplashPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);

    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: Builder(
                    builder: (context) {
                      final px = (96 * MediaQuery.devicePixelRatioOf(context)).round();
                      return Image.asset('assets/images/logo.png', height: 96, cacheWidth: px, cacheHeight: px);
                    },
                  ),
                ),
                const SizedBox(height: 24),
                Text('Ark Novel', style: theme.textTheme.headlineMedium),
                const SizedBox(height: 32),
                SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5, color: theme.colorScheme.primary)),
                const SizedBox(height: 16),
                TextButton(onPressed: () => ref.read(sessionProvider.notifier).enterLocalShelf(), child: const Text('先进入本地书架')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
