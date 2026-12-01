# 銅鑼タイマーの設定（5 分の LT 用）
# 書き方は README.md の「設定ファイル」を参照
@{
    # ===== 全体 =====
    InitialSize    = 300        # 起動時のウィンドウサイズ（px）
    MinSize        = 120        # 最小サイズ（px）
    ShowTime       = $false     # 中央の時間（0:20 など）を出す
    ShowRound      = $false     # 右下の回数（3/8 など）を出す
    StartFlashText = 'START'    # 開始した時に中央に一瞬だけ出す文字。'' で出さない
    StartFlashSec  = 1          # その表示秒数
    EndText        = '完'       # 終了した時に右下に出す文字。'' で出さない
    RingShowSec    = 1          # 音を鳴らした後に鳴動画像（RingImage）を出す秒数
    IdleBg         = '#404dc2'  # 開始する前（リセット後も）の背景色。置き場所合わせ用。'' なら最初のセッションの Bg

    # ===== セッション（上から順に進む）=====
    # Type: 'count'  … 数えるだけ（音も鳴動画像もなし）
    #       'normal' … 音を鳴らし、鳴動画像を出してから数える
    #       'end'    … ここで止まる。鳴動画像と EndText をリセットするまで出す
    # Sound / Play / Bg / Image / RingImage / RingBg は、書かなければ前のセッションと同じ
    # 回ごとに鳴動画像を変える時は、Repeat を使わずにセッションを分けて書く（例）
    #   @{ Type = 'normal'; Name = '銅鑼 1'; Sec = 30; Sound = 'dora.wav'; RingImage = 'ring1.png' }
    #   @{ Type = 'normal'; Name = '銅鑼 2'; Sec = 30; RingImage = 'ring2.png' }
    Sessions = @(
        @{ Type = 'count';  Name = '導入';     Sec = 60; Bg = '#FFFFFF'; Image = '' }
        @{ Type = 'normal'; Name = 'スタート'; Sec = 30; Sound = 'start.wav'; Image = 'normal.png' }
        @{ Type = 'normal'; Name = '銅鑼';     Sec = 30; Sound = 'dora.wav'; Repeat = 7 }
        @{ Type = 'end';    Name = '終了';     Play = $false }
    )
}
