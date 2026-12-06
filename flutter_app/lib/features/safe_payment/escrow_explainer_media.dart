// Where BROKA's escrow explainer is, and how long it is (2026-12-05).
//
// THE VIDEO AND ITS PICTURE ARE NOT IN THE APP. Both live on BROKA's own video
// host (Cloudflare R2, videos.broka.co.ke), the same objects the website uses
// (web/src/lib/safety.ts, ESCROW_EXPLAINER): the app streams the video when
// someone presses play, and shows the picture as the card's preview. Nothing
// is in assets/ and nothing is declared in pubspec.yaml for either - the
// whole assets/ folder is 8.6 MB, the video alone 20.3 MB - and
// test/escrow_explainer_test.dart checks both, and checks that this file and
// the website's name the same two addresses: both platforms play one video.
//
// The picture is a separate object next to the MP4: the video's frame at
// 9.6 s ("Here's where escrow comes in"), 1112x624 like the video, as WebP. It
// has to be uploaded to the host; until it is, the card draws its own
// gradient behind the play button and BrokaImage remembers the 404 for ten
// minutes instead of asking again on every build.

/// The video: H.264 and AAC in an MP4 whose index is at the front, so the
/// platform's player starts it without downloading the file first.
const String kEscrowExplainerUrl = 'https://videos.broka.co.ke/education/escrow-explainer.mp4';

/// The card's preview picture: a frame of the video.
const String kEscrowExplainerThumbnailUrl =
    'https://videos.broka.co.ke/education/escrow-explainer-thumbnail.webp';

/// What the card's badge says, and what a screen reader says in its place.
const String kEscrowExplainerLength = '1:15';
const String kEscrowExplainerLengthSpoken = '1 minute 15 seconds';
