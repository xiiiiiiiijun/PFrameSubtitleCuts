clc;
clear;
t0 = tic;  % 开始计时
%% ================== 参数区（按需改） ==================
video_path   = 'C:\Users\lhc\Desktop\硕士课程\数字图像处理与分析\字幕识别\新聞女王_01_分段_10.mp4';  % 输入视频
out_dir      = '';                    % 为空→自动生成到视频同级的/pkt_triggers
EXPORT_IMG   = true;                  % 是否导出触发帧图片
img_prefix   = 'Psize_';              % 导出图片名前缀（可选）

% 触发逻辑参数（仅对 P 帧 pkt_size）
K      = 20;      % P帧滑窗长度（中位数+MAD基线）
lambda = 4.0;     % 统计阈值倍数：thr = median + lambda * MAD
alpha  = 1.6;     % 与“上一张P帧”的倍率阈值： s / s_prevP >= alpha
use_beta_confirm = false; % 持续性确认：下一张P也需高于基线β倍
beta    = 1.2;    % （仅当 use_beta_confirm==true 时生效）
GAP_P   = 6;      % 去抖：两次触发间至少隔多少张P帧

USE_GOP_BASE   = true;   % 遇到 IDR/I 重置P帧基线（按GOP内统计）
USE_IDR_SCENE  = true;   % 碰到 key_frame=1 的 I 当“场切标记”（不直接触发）

FFPROBE_IN_PATH = true;  % ffprobe 已加入系统 PATH（推荐）
ffprobe_bin     = 'ffprobe'; % 或写绝对路径，如 'C:\ffmpeg\bin\ffprobe.exe'

%% ================== 输出与中间文件 =====================
if isempty(out_dir)
    [vp_dir, vp_name, ~] = fileparts(video_path);
    out_dir = fullfile(vp_dir, 'pkt_triggers');
end
if ~exist(out_dir,'dir'); mkdir(out_dir); end
json_path = fullfile(out_dir, [vp_name '_frames.json']);

%% ================== 1) ffprobe 取逐帧信息 ==============
if ~FFPROBE_IN_PATH
    error('请将 ffprobe 加入 PATH，或把 ffprobe_bin 改为绝对路径。');
end

cmd = sprintf(['"%s" -v error -select_streams v:0 -show_frames ' ...
               '-show_entries frame=pict_type,pkt_size,pts_time,key_frame ' ...
               '-of json "%s" > "%s"'], ffprobe_bin, video_path, json_path);
st = system(cmd);
if st~=0 || ~exist(json_path,'file')
    error('ffprobe 执行失败或未生成 JSON：\n%s', cmd);
end

txt = fileread(json_path);
J = jsondecode(txt);
if ~isfield(J,'frames')
    error('ffprobe JSON 无 frames 字段。');
end

raw = J.frames; n = numel(raw);
types = repmat('P', n, 1);
pkt   = zeros(n,1);
pts   = nan(n,1);
keyf  = zeros(n,1);

parfor i=1:n
    % pict_type
    if isfield(raw(i),'pict_type') && ~isempty(raw(i).pict_type)
        types(i) = char(raw(i).pict_type(1));
    else
        types(i) = 'P';
    end
    % pkt_size
    if isfield(raw(i),'pkt_size') && ~isempty(raw(i).pkt_size)
        pkt(i) = str2double(raw(i).pkt_size);
    else
        pkt(i) = NaN;
    end
    % pts_time / best_effort_timestamp_time
    if isfield(raw(i),'pts_time') && ~isempty(raw(i).pts_time)
        pts(i) = str2double(raw(i).pts_time);
    elseif isfield(raw(i),'best_effort_timestamp_time') && ~isempty(raw(i).best_effort_timestamp_time)
        pts(i) = str2double(raw(i).best_effort_timestamp_time);
    end
    % key_frame
    if isfield(raw(i),'key_frame') && ~isempty(raw(i).key_frame)
        keyf(i) = double(raw(i).key_frame);
    else
        keyf(i) = 0;
    end
end

%% ================== 2) 跑触发伪代码（P帧大小） =========
P_hist = [];                 % 最近K个P的pkt_size（仅P）
last_P_seen   = 0;           % 已见到的P计数（用于 GAP_P）
lastTrig_P    = -inf;        % 上次触发发生在第几个P
in_gop        = false;       % GOP基线是否已初始化
trig_idx_json = [];          % 触发帧（在 JSON/显示顺序中的下标）
trig_pts      = [];          % 触发时刻（秒）
trig_pkt      = [];          % 触发帧包大小

fprintf('>> 扫描帧（按显示顺序）...\n');
for i=1:n
    t = types(i);
    if t=='B'
        continue;  % B 帧完全跳过
    end

    if t=='I'
        if USE_IDR_SCENE && keyf(i)==1
            % IDR：GOP重启标记（不直接作为字幕触发）
            in_gop = false;
        end
        if USE_GOP_BASE
            % I 帧处重置P基线（下一个P重新建基线）
            P_hist = [];
        end
        continue;
    end

    % -------- 到这里是 P 帧 --------
    s = pkt(i); if isnan(s), s = 0; end
    last_P_seen = last_P_seen + 1;

    if ~in_gop
        % 新GOP第一张P：建立基线
        P_hist = [P_hist, s]; if numel(P_hist)>K, P_hist = P_hist(end-K+1:end); end
        in_gop = true;
        continue
    end

    % 基线（中位数+MAD）
    med = median(P_hist);
    mad = median(abs(P_hist - med));
    if mad < 1e-6, mad = 1e-6; end
    thr = med + lambda * mad;

    % 跃迁（与上一张P的倍率）
    s_prevP = P_hist(end);
    jump_ok = (s / max(s_prevP,1)) >= alpha;

    stat_ok = s > thr;
    gap_ok  = (last_P_seen - lastTrig_P) >= GAP_P;

    beta_ok = true;
    if use_beta_confirm
        % 向前看“下一张P”的包大小
        j = i+1; s_nextP = NaN;
        while j<=n
            if types(j)=='P'
                s_nextP = pkt(j); break;
            end
            j = j+1;
        end
        if ~isnan(s_nextP)
            beta_ok = (s_nextP / max(med,1)) >= beta;
        end
    end

    if stat_ok && jump_ok && gap_ok && beta_ok
        trig_idx_json(end+1,1) = i;
        trig_pts(end+1,1)      = pts(i);
        trig_pkt(end+1,1)      = s;
        lastTrig_P = last_P_seen;
    end

    % 更新滑窗
    P_hist = [P_hist, s]; if numel(P_hist)>K, P_hist = P_hist(end-K+1:end); end
end

%% ================== 3) 打印结果 + 保存索引 =============
fprintf('\n=== 触发结果（按显示顺序的 JSON 下标 / 时间） ===\n');
for k=1:numel(trig_idx_json)
    fprintf('  #%d  idx=%d  t=%.3fs  pkt=%d bytes\n', k, trig_idx_json(k), trig_pts(k), trig_pkt(k));
end
T = table(trig_idx_json, trig_pts, trig_pkt, ...
    'VariableNames', {'json_index','pts_time','pkt_size'});
writetable(T, fullfile(out_dir, 'pframe_triggers.csv'));
fprintf('已写出索引：%s\n', fullfile(out_dir,'pframe_triggers.csv'));
elapsed = toc(t0);
fprintf('总运行时间：%.3f 秒（≈ %.2f 分钟）\n', elapsed, elapsed/60);

%% ================== 4) 可选：导出触发帧图片 =============
if EXPORT_IMG
    fprintf('\n>> 导出触发帧图片到：%s\n', out_dir);
    vr = VideoReader(video_path);
    want_idx = trig_idx_json(:)';         % 需要导出的“显示顺序帧下标”
    want_set = false(1, n);
    want_set(want_idx) = true;

    % 说明：这里假设 VideoReader 逐帧读取与 ffprobe 的 frames[] 顺序一致（显示顺序）。
    % 若个别视频存在差异，可改为按 pts_time 匹配最近帧时间导出。
    i = 0; ksave = 0;
    while hasFrame(vr)
        f = readFrame(vr); i = i + 1;
        if i<=n && want_set(i)
            ksave = ksave + 1;
            out_png = fullfile(out_dir, sprintf('%s%05d_idx%d_t%.3f.png', img_prefix, ksave, i, pts(i)));
            imwrite(f, out_png);
        end
    end

    % 兜底：如果读满视频发现导出张数 < 触发数，提示用“按时间”方式导出
    if ksave < numel(want_idx)
        warning(['按帧序导出的数量(%d) < 触发数(%d)。' ...
                 '个别容器可能存在显示顺序差异，建议改成按 pts_time 匹配导出。'], ...
                 ksave, numel(want_idx));
        % 参考实现（留作注释）：
        % vr = VideoReader(video_path);
        % all_times = (0:vr.NumFrames-1)/vr.FrameRate; % 近似
        % 对每个 trig_pts(k)，找到 abs(all_times - trig_pts(k)) 最小的帧号导出
    end
end

fprintf('\n完成。\n');

