import 'dart:async';
import 'dart:io';

import 'package:bili_api/bili_api.dart';

import '../../../core/logging/core_diagnostic_log.dart';
import '../../../core/network/api_requests.dart';
import '../../../core/storage/image_byte_cache.dart';
import '../../../domain/request_cancellation.dart';
import '../../../domain/video.dart';
import '../../../domain/media_cdn.dart';
import '../../../domain/audio_quality.dart';
import '../../../domain/app_failure.dart';
import '../domain/playback_repository.dart';
import '../domain/comment_window.dart';
import '../domain/high_energy_trend.dart';
import 'high_energy_cache.dart';
import 'app_play_info_provider.dart';
import 'play_info_merge.dart';
import 'featured_play_info_cache.dart';
import 'dash_media_selection.dart';
import 'playback_enhancement_policy.dart';

class ApiPlaybackRepository
    implements
        PlaybackRepository,
        IndexedCommentRepository,
        PlaybackMetadataRepository,
        PlaybackViewerRepository,
        HighEnergyRepository,
        VoicePlaybackRepository {
  ApiPlaybackRepository(
    this.api,
    this.requests, {
    this.cdnPreference,
    this.audioQualityPreference,
    this.avoidHdrPreference,
    this.enhancementPolicy,
    this.appPlayInfo,
    this.imageDimensions,
  });
  final BiliApiClient api;
  final ApiRequests requests;
  final Future<MediaCdnPreference> Function()? cdnPreference;
  final Future<AudioQualityPreference> Function()? audioQualityPreference;
  final Future<bool> Function()? avoidHdrPreference;
  final Future<PlaybackEnhancementPolicy> Function()? enhancementPolicy;
  final AppPlayInfoProvider? appPlayInfo;
  final Future<({int width, int height})> Function(Uri)? imageDimensions;
  late final featuredPlayInfo = FeaturedPlayInfoCache(
    requests,
    (video, cid, token) => requests.run(
      (context) => api.getPlayInfo(video.value, cid, qn: 129, context: context),
      cancellation: token,
    ),
  );

  late final _highEnergyCache = HighEnergyCache(requests);

  @override
  Future<String?> onlineViewers(
    VideoId video,
    String cid, {
    required RequestCancellation cancellation,
  }) => requests.run(
    (context) =>
        PlaybackMetadataClient(api)
            .onlineViewers(video.value, cid, context: context),
    cancellation: cancellation,
  );

  @override
  Future<HighEnergyTrend?> highEnergy(
    VideoDetail video,
    VideoPart part, {
    required RequestCancellation cancellation,
  }) {
    final aid = video.aid;
    if (aid == null || !video.summary.id.isValid) return Future.value();
    return _highEnergyCache.load(
      '$aid:${video.summary.id.value}:${part.cid}',
      cancellation,
      (token) => requests.run((context) async {
        final data = await HighEnergyClient(api)
            .load(aid, part.cid, video.summary.id.value, context: context);
        if (data == null) return null;
        return HighEnergyTrend(
          step: data.step,
          span: data.span,
          points: [
            for (final point in data.points)
              HighEnergyPoint(point.fraction, point.intensity),
          ],
        );
      }, cancellation: token),
    );
  }

  @override
  Future<PlaybackMetadata> metadata(
    VideoDetail video,
    VideoPart part, {
    required RequestCancellation cancellation,
  }) => requests.run((context) async {
    final aid =
        video.aid ??
        (await api.getVideoDetail(
          video.summary.id.value,
          context: context,
        )).aid;
    final data = await PlaybackMetadataClient(api)
        .load(aid, part.cid, context: context);
    return PlaybackMetadata(
      subtitles: List.unmodifiable(data.subtitles.map(_subtitle)),
      chapters: List.unmodifiable(
        data.chapters.map(
          (c) => VideoChapter(start: c.start, end: c.end, title: c.title),
        ),
      ),
      subtitleFailure: switch (data.subtitleFailure) {
        final failure? => mapApiFailure(failure),
        null => null,
      },
      chapterFailure: switch (data.chapterFailure) {
        final failure? => mapApiFailure(failure),
        null => null,
      },
    );
  }, cancellation: cancellation);

  @override
  Future<VideoStoryboard?> storyboard(
    VideoId video,
    String cid, {
    required RequestCancellation cancellation,
  }) => requests.run((context) async {
    final data = await PlaybackMetadataClient(api)
        .storyboard(video.value, cid, context: context);
    if (data == null) return null;
    var width = data.tileWidth;
    var height = data.tileHeight;
    if (data.needsImageDimensions) {
      final size = await _storyboardImageDimensions(data.images.first, context);
      // Every page uses the declared grid. Do not guess a standard tile size:
      // older PGC sheets can differ from newer videos and from one another.
      if (size.width % data.columns != 0 || size.height % data.rows != 0) {
        throw const ApiFailure(ApiFailureCategory.protocol, 'video_storyboard');
      }
      final measuredWidth = size.width ~/ data.columns;
      final measuredHeight = size.height ~/ data.rows;
      if (measuredWidth < 1 ||
          measuredHeight < 1 ||
          measuredWidth > 4096 ||
          measuredHeight > 4096 ||
          (width != 0 && width != measuredWidth) ||
          (height != 0 && height != measuredHeight)) {
        throw const ApiFailure(ApiFailureCategory.protocol, 'video_storyboard');
      }
      width = measuredWidth;
      height = measuredHeight;
    }
    return VideoStoryboard(
      columns: data.columns,
      rows: data.rows,
      tileWidth: width,
      tileHeight: height,
      images: data.images,
      times: data.times,
    );
  }, cancellation: cancellation);

  Future<({int width, int height})> _storyboardImageDimensions(
    Uri image,
    ApiRequestContext context,
  ) async {
    const endpoint = 'video_storyboard';
    final loader = imageDimensions;
    if (loader == null) {
      throw const ApiFailure(ApiFailureCategory.protocol, endpoint);
    }
    final signal = context.cancellation;
    if (signal?.isCancelled == true) {
      throw const ApiFailure(ApiFailureCategory.cancelled, endpoint);
    }
    final remaining =
        context.deadline?.difference(DateTime.now()) ??
        const Duration(seconds: 25);
    if (remaining <= Duration.zero) {
      throw const ApiFailure(ApiFailureCategory.timeout, endpoint);
    }
    try {
      // Cancelling this consumer must not abort a shared image-cache request
      // used by another widget. The cache owns its bounded transport lifetime.
      return await Future.any([
        loader(image),
        if (signal != null)
          signal.whenCancelled.then<({int width, int height})>((_) {
            throw const ApiFailure(ApiFailureCategory.cancelled, endpoint);
          }),
      ]).timeout(remaining);
    } on ApiFailure {
      rethrow;
    } on ImageLoadCancelled {
      throw const ApiFailure(ApiFailureCategory.cancelled, endpoint);
    } on TimeoutException {
      throw const ApiFailure(ApiFailureCategory.timeout, endpoint);
    } on SocketException {
      throw const ApiFailure(ApiFailureCategory.network, endpoint);
    } on HttpException {
      throw const ApiFailure(ApiFailureCategory.network, endpoint);
    } on Exception {
      throw const ApiFailure(ApiFailureCategory.protocol, endpoint);
    }
  }

  @override
  Future<PlaybackMedia> resolve(
    VideoId video,
    String cid, {
    required int quality,
    VideoCodecPreference preferredCodec = VideoCodecPreference.h264,
    required RequestCancellation cancellation,
  }) => _resolve(
    video,
    cid,
    quality: quality,
    preferredCodec: preferredCodec,
    cancellation: cancellation,
    voice: const PlaybackVoice.original(),
  );

  @override
  Future<PlaybackMedia> resolveVoice(
    VideoId video,
    String cid, {
    required PlaybackVoice voice,
    required int quality,
    required VideoCodecPreference preferredCodec,
    required RequestCancellation cancellation,
  }) => _resolve(
    video,
    cid,
    quality: quality,
    preferredCodec: preferredCodec,
    cancellation: cancellation,
    voice: voice,
    usePrepared: false,
  );

  Future<PlaybackMedia> resolveForFeaturedPreparation(
    VideoId video,
    String cid, {
    required int quality,
    required VideoCodecPreference preferredCodec,
    required RequestCancellation cancellation,
  }) async {
    if (cancellation.isCancelled) {
      throw const AppFailure(AppFailureKind.cancelled, '预加载已取消');
    }
    // A long viewing pause can outlive the UI's original lease. Hold the
    // renewed signed URLs until this native candidate is discarded or adopted.
    cancellation.onCancel(
      featuredPlayInfo.prepare(video, cid, forStandby: true),
    );
    return _resolve(
      video,
      cid,
      quality: quality,
      preferredCodec: preferredCodec,
      cancellation: cancellation,
      voice: const PlaybackVoice.original(),
      speculative: true,
    );
  }

  Future<PlaybackMedia> _resolve(
    VideoId video,
    String cid, {
    required PlaybackVoice voice,
    required int quality,
    required VideoCodecPreference preferredCodec,
    required RequestCancellation cancellation,
    bool speculative = false,
    bool usePrepared = true,
  }) => requests.run((context) async {
    final enhancements =
        await enhancementPolicy?.call() ?? PlaybackEnhancementPolicy.disabled;
    // Discover the full entitled DASH ladder before applying the preference.
    // Explicit 8K must not be translated to the HDR discovery tier 129.
    final app = appPlayInfo;
    final useApp =
        app != null &&
        (quality > 80 ||
            enhancements.unlockHighestBitrate ||
            enhancements.unlimitedQualityTrial);
    // A featured handoff may already own this read; share it instead of
    // issuing a second identical request. Retries and route recovery must
    // resolve fresh signed URLs, so they skip the prepared snapshot.
    final pending = usePrepared && voice.isOriginal
        ? featuredPlayInfo.take(
            video,
            cid,
            context.cancellation,
            speculative: speculative,
            supplement: (
              quality: quality,
              load: (info, token) => requests.run(
                (context) => _supplementQuality(
                  info,
                  video,
                  cid,
                  quality,
                  voice,
                  context,
                ),
                cancellation: token,
              ),
            ),
          )
        : null;
    final prepared = pending == null ? null : await pending;
    if (speculative && prepared == null) {
      throw const AppFailure(AppFailureKind.cancelled, '相邻媒体地址已失效');
    }
    late ApiPlayInfo info;
    var playSource = 'web';
    try {
      info =
          prepared ??
          await api.getPlayInfo(
            video.value,
            cid,
            qn: quality == 127 ? 127 : 129,
            language: voice.languageCode,
            productionType: voice.productionType,
            unlockHighestBitrate: enhancements.unlockHighestBitrate,
            unlimitedQualityTrial: enhancements.unlimitedQualityTrial,
            context: context,
          );
    } on ApiFailure catch (failure) {
      if (app == null ||
          !useApp ||
          !const {
            ApiFailureCategory.permission,
            ApiFailureCategory.unavailable,
          }.contains(failure.category)) {
        rethrow;
      }
      try {
        final candidate = await app.resolve(
          bvid: video.value,
          cid: cid,
          quality: enhancements.unlockHighestBitrate ? 127 : quality,
          language: voice.languageCode,
          productionType: voice.productionType,
          unlimitedQualityTrial: enhancements.unlimitedQualityTrial,
          context: context,
        );
        if (candidate.isPreview) rethrow;
        info = candidate;
        playSource = 'app';
      } on ApiFailure catch (appFailure) {
        if (appFailure.category == ApiFailureCategory.cancelled) rethrow;
        throw failure;
      } on AppFailure catch (appFailure) {
        if (appFailure.kind == AppFailureKind.cancelled) rethrow;
        throw failure;
      }
    }
    if (prepared == null &&
        playSource == 'web' &&
        !enhancements.unlockHighestBitrate &&
        needsPlayInfoSupplement(info, quality)) {
      info = await _supplementQuality(
        info,
        video,
        cid,
        quality,
        voice,
        context,
      );
    }
    // CDN 请求头互斥（实测）：Web 签发的 URL 需要 Web Referer/UA，App 签发
    // 的 URL 带 Referer 必被拒。因此高画质不能把 App 视频轨混进 Web 音轨，
    // 而是像官方客户端那样整套使用 PlayView 的音视频与 App 请求头。
    ApiPlayInfo? appInfo;
    if (app != null && useApp && playSource == 'web' && voice.isOriginal) {
      try {
        final candidate = await app.resolve(
          bvid: video.value,
          cid: cid,
          quality: enhancements.unlockHighestBitrate ? 127 : quality,
          language: voice.languageCode,
          productionType: voice.productionType,
          unlimitedQualityTrial: enhancements.unlimitedQualityTrial,
          context: context,
        );
        if (!candidate.isPreview &&
            candidate.dashVideo.isNotEmpty &&
            candidate.dashAudio.isNotEmpty &&
            candidate.dashVideo.any((track) => track.id > 80)) {
          appInfo = candidate;
        }
      } on ApiFailure catch (failure) {
        if (failure.category == ApiFailureCategory.cancelled) rethrow;
        // A complete Web response remains usable when optional App reads fail.
      } on AppFailure catch (failure) {
        if (failure.kind == AppFailureKind.cancelled) rethrow;
        // Expired or unavailable App identity must not discard Web playback.
      }
    }
    if (!voice.isOriginal &&
        (info.currentLanguage != voice.languageCode ||
            info.productionType != voice.productionType ||
            !info.voices.any(
              (option) =>
                  option.languageCode == voice.languageCode &&
                  option.productionType == voice.productionType,
            ))) {
      throw const AppFailure(AppFailureKind.playback, '所选语音暂不可用，请切回原声');
    }
    final audioQuality =
        await audioQualityPreference?.call() ?? AudioQualityPreference.aac192;
    final avoidHdr = await avoidHdrPreference?.call() ?? false;
    final cdn = await cdnPreference?.call() ?? MediaCdnPreference.automatic;
    const webHeaders = {
      'Referer': 'https://www.bilibili.com/',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36',
    };
    const appHeaders = {
      // PlayView 签发的视频 URL 要求 App UA，且带 Referer 会被 CDN 拒绝。
      'User-Agent':
          'Mozilla/5.0 BiliDroid/9.0.1 (bbcallen@gmail.com) os/android '
          'model/phone mobi_app/android build/9190000 channel/master '
          'innerVer/9190000 osVer/17 network/2',
    };
    final appWholeSource = appInfo ?? (playSource == 'app' ? info : null);
    var fromApp = appWholeSource != null;
    final source = appWholeSource ?? info;
    // Single-file UGC (non-DASH) source. App PlayView always returns DASH, so
    // a progressive track only exists on the Web response; prefer App DASH
    // when available and fall back to the Web single file otherwise.
    final progressive = source.progressive;
    if (progressive != null) {
      return PlaybackMedia(
        kind: PlaybackMediaKind.progressive,
        video: PlaybackTrack(
          urls: orderMediaCdnUrls([
            progressive.url,
            ...progressive.backupUrls,
          ], cdn),
          codec: progressive.codecs,
          bandwidth: progressive.bandwidth,
        ),
        audio: null,
        quality: progressive.id,
        qualities: source.acceptQuality,
        duration: source.duration,
        headers: fromApp ? appHeaders : webHeaders,
      );
    }
    var media = selectDashMedia(
      source,
      audioQuality: audioQuality,
      quality: quality,
      preferredCodec: preferredCodec,
      unlockHighestBitrate: enhancements.unlockHighestBitrate,
      avoidHdrDolby: avoidHdr,
      cdnPreference: cdn,
      headers: fromApp ? appHeaders : webHeaders,
    );
    // The menu must match reality: probe every App-sourced high tier (in
    // parallel) and keep only the ones the CDN actually serves, so no dead
    // entry survives in the quality list.
    var probeStatus = 0;
    if (fromApp) {
      final highTiers = source.dashVideo
          .map((track) => track.id)
          .where((id) => id > 80)
          .toSet();
      if (highTiers.isNotEmpty) {
        final playable = await Future.wait([
          for (final tier in highTiers.take(8))
            () async {
              final track = source.dashVideo.firstWhere(
                (candidate) => candidate.id == tier,
              );
              final status = await api.probeMediaStatus(
                track.url,
                headers: appHeaders,
              );
              // null means inconclusive; keep the tier rather than over-hide.
              return (
                tier: tier,
                playable: status == null || status == 200 || status == 206,
                status: status ?? 0,
              );
            }(),
        ]);
        probeStatus = playable
            .firstWhere(
              (result) => result.tier == media.quality,
              orElse: () => (tier: 0, playable: true, status: 0),
            )
            .status;
        final playableTiers = [
          for (final result in playable)
            if (result.playable) result.tier,
        ];
        final anyHighPlayable = highTiers
            .take(8)
            .any((tier) => playableTiers.contains(tier));
        if (anyHighPlayable) {
          // Keep verified tiers (and everything the Web source already offers
          // at or below 1080P) so the menu never lists a dead entry.
          final webLow = info.dashVideo
              .map((track) => track.id)
              .where((id) => id <= 80);
          media = media.restrictQualities(
            {...webLow, ...playableTiers}.toList()..sort(),
          );
          if (!playableTiers.contains(media.quality) && media.quality > 80) {
            // The requested tier was rejected: pick the best verified one.
            media = selectDashMedia(
              source,
              audioQuality: audioQuality,
              quality: playableTiers.reduce((a, b) => a > b ? a : b),
              preferredCodec: preferredCodec,
              unlockHighestBitrate: enhancements.unlockHighestBitrate,
              avoidHdrDolby: avoidHdr,
              cdnPreference: cdn,
              headers: appHeaders,
            );
          }
        } else {
          // Every high tier is refused: fall back to the whole Web source.
          final fallback = appInfo == null ? source : info;
          media = selectDashMedia(
            fallback,
            audioQuality: audioQuality,
            quality: 80,
            preferredCodec: preferredCodec,
            avoidHdrDolby: avoidHdr,
            cdnPreference: cdn,
            headers: appInfo == null ? appHeaders : webHeaders,
          );
          fromApp = appInfo == null;
        }
      }
    }
    playSource = fromApp ? 'app' : 'web';
    requests.diagnostics?.record(
      CoreDiagnosticEvent.playInfoResolved,
      playSource: playSource,
      requestedQuality: quality,
      selectedQuality: media.quality,
      probeHttpStatus: probeStatus == 0 ? null : probeStatus,
      videoQualities: source.dashVideo.map((track) => track.id).toList(),
      audioQualities: source.dashAudio.map((track) => track.id).toList(),
    );
    return media;
  }, cancellation: cancellation);

  Future<ApiPlayInfo> _supplementQuality(
    ApiPlayInfo info,
    VideoId video,
    String cid,
    int quality,
    PlaybackVoice voice,
    ApiRequestContext context,
  ) async {
    // The discovery read already returned the full ladder; this single-target
    // read only fills the exact tier the caller asked for.
    try {
      final supplement = await api.getPlayInfo(
        video.value,
        cid,
        qn: quality,
        language: voice.languageCode,
        productionType: voice.productionType,
        context: context,
      );
      if (supplement.currentLanguage == info.currentLanguage &&
          supplement.productionType == info.productionType) {
        return mergeApiPlayInfo(info, supplement);
      }
    } on ApiFailure catch (failure) {
      // The discovery response already contains complete playable media.
      // An optional lower-quality read must not discard that valid source.
      if (failure.category == ApiFailureCategory.cancelled ||
          failure.category == ApiFailureCategory.authentication) {
        rethrow;
      }
    }
    return info;
  }

  @override
  Future<List<TimedComment>> comments(
    String cid,
    int segment, {
    required RequestCancellation cancellation,
  }) => requests.run(
    (context) =>
        api.mapDanmakuSegment(cid, segment, _wireComments, context: context),
    cancellation: cancellation,
  );

  @override
  Future<CommentSegment> commentSegment(
    String cid,
    int segment, {
    required RequestCancellation cancellation,
  }) => requests.run(
    (context) =>
        api.mapDanmakuSegment(cid, segment, _indexComments, context: context),
    cancellation: cancellation,
  );

  static CommentSegment _indexComments(List<ApiDanmakuItem> comments) =>
      CommentSegment.fromEvents(_mapComments(comments));

  static List<TimedComment> _wireComments(List<ApiDanmakuItem> comments) =>
      _mapComments(comments).toList(growable: false);

  static Iterable<TimedComment> _mapComments(List<ApiDanmakuItem> comments) =>
      comments
          .where((item) => item.mode == 1 || item.mode == 4 || item.mode == 5)
          .map(
            (item) => TimedComment(
              id: item.id,
              position: item.progress,
              text: item.content,
              mode: item.mode,
              color: item.color,
              colorful: item.colorful == 60001,
              fontSize: item.fontSize.toDouble(),
              weight: item.weight,
            ),
          );

  @override
  Future<List<SubtitleTrack>> subtitles(
    VideoId video,
    String cid, {
    required RequestCancellation cancellation,
  }) => requests.run((context) async {
    final detail = await api.getVideoDetail(video.value, context: context);
    final tracks = await api.getSubtitleTracks(
      detail.aid,
      cid,
      context: context,
    );
    return tracks.map(_subtitle).toList(growable: false);
  }, cancellation: cancellation);

  @override
  Future<List<SubtitleCue>> subtitleCues(
    SubtitleTrack track, {
    required RequestCancellation cancellation,
  }) => requests.run((context) async {
    final cues = await api.getSubtitleCues(track.uri, context: context);
    return cues
        .map((cue) => SubtitleCue(cue.start, cue.end, cue.text))
        .toList(growable: false);
  }, cancellation: cancellation);

  static SubtitleTrack _subtitle(ApiSubtitleTrack track) => SubtitleTrack(
    track.label,
    track.url,
    id: track.id,
    languageCode: track.languageCode,
    type: track.type,
    aiType: track.aiType,
    aiStatus: track.aiStatus,
  );
}
