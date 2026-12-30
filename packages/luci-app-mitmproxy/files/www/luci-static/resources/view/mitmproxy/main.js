'use strict';
'require view';
'require dom';
'require fs';
'require poll';
'require ui';

function callCtl(args) {
	return fs.exec('/usr/sbin/mitmproxy-ctl', args).then(function(res) {
		var text = (res && res.stdout) ? res.stdout.trim() : '';
		var data;
		try {
			data = JSON.parse(text || '{}');
		} catch (e) {
			throw new Error((res && (res.stderr || res.stdout)) || 'mitmproxy-ctl 没有返回结果');
		}
		if (!data.ok)
			throw new Error(data.error || '操作失败');
		return data;
	});
}

function fmtTime(ts) {
	if (!ts)
		return '--';
	var d = new Date(ts * 1000);
	return d.toLocaleString();
}

function downloadText(filename, text) {
	var blob = new Blob([ text ], { type: 'application/x-pem-file' });
	var url = URL.createObjectURL(blob);
	var a = E('a', { href: url, download: filename });
	document.body.appendChild(a);
	a.click();
	a.remove();
	URL.revokeObjectURL(url);
}

return view.extend({
	load: function() {
		return callCtl([ 'status' ]);
	},

	render: function(status) {
		var self = this;
		this.status = status || {};
		this.selected = null;

		var root = E('div', { 'class': 'cbi-map', 'id': 'mitmproxy-app' }, [
			E('h2', {}, [ 'HTTPS 抓包' ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				'在本机运行 mitmproxy，查看经过代理的 HTTP 请求，并在安装证书后解密 HTTPS。记录只保存在路由器内存中。'
			])
		]);

		this.banner = E('div', { 'class': 'alert-message warning', 'style': 'margin: 12px 0;' });
		this.statusBox = E('div', { 'class': 'cbi-section' });
		this.formBox = E('div', { 'class': 'cbi-section' });
		this.caBox = E('div', { 'class': 'cbi-section' });
		this.flowBox = E('div', { 'class': 'cbi-section' });
		this.detailBox = E('div', { 'class': 'cbi-section' });

		root.appendChild(this.banner);
		root.appendChild(this.statusBox);
		root.appendChild(this.formBox);
		root.appendChild(this.caBox);
		root.appendChild(this.flowBox);
		root.appendChild(this.detailBox);

		this.paint(this.status);
		this.refreshFlows();

		poll.add(function() {
			return callCtl([ 'status' ]).then(function(next) {
				self.status = next;
				self.paintStatus(next);
				return self.refreshFlows();
			}).catch(function() {});
		}, 5);

		return root;
	},

	paint: function(status) {
		this.paintBanner(status);
		this.paintStatus(status);
		this.paintForm(status);
		this.paintCa(status);
	},

	paintBanner: function(status) {
		var lines = [
			'只用于你管理的设备和网络。启用 HTTPS 解密前，需要在客户端安装本页提供的 CA 证书。'
		];
		if (status.mode === 'transparent')
			lines.push('透明模式会把局域网客户端访问的 80/443 转到本代理。若已开启 OpenClash / Mihomo，请先停用其透明分流，否则规则会互相抢流量。');
		if (status.openclash)
			lines.push('检测到本机存在 OpenClash 或 Mihomo。透明模式启用前请确认对方的转发规则已关闭。');
		dom.content(this.banner, lines.join(' '));
	},

	paintStatus: function(status) {
		var state = status.running ? '运行中' : '已停止';
		var color = status.running ? '#15803d' : '#64748b';
		dom.content(this.statusBox, [
			E('h3', {}, [ '运行状态' ]),
			E('div', { 'class': 'cbi-section-node' }, [
				E('div', { 'style': 'display:flex;gap:18px;flex-wrap:wrap;align-items:center;' }, [
					E('strong', { 'style': 'color:' + color + ';font-size:18px;' }, [ state ]),
					E('span', {}, [ '模式：' + (status.mode === 'transparent' ? '透明代理' : '显式代理') ]),
					E('span', {}, [ '代理地址：' + (status.proxy || '--') ]),
					E('span', {}, [ '记录：' + (status.flow_count || 0) ]),
					E('span', {}, [ status.https_decrypt ? 'HTTPS 解密已开' : 'HTTPS 解密已关' ])
				]),
				E('div', { 'style': 'margin-top:12px;display:flex;gap:8px;flex-wrap:wrap;' }, [
					E('button', {
						'class': 'btn cbi-button cbi-button-apply',
						'click': ui.createHandlerFn(this, 'handleStart')
					}, [ '启动' ]),
					E('button', {
						'class': 'btn cbi-button cbi-button-reset',
						'click': ui.createHandlerFn(this, 'handleStop')
					}, [ '停止' ]),
					E('button', {
						'class': 'btn cbi-button',
						'click': ui.createHandlerFn(this, 'handleClear')
					}, [ '清空记录' ])
				])
			])
		]);
	},

	paintForm: function(status) {
		this.modeSelect = E('select', { 'class': 'cbi-input-select' }, [
			E('option', { 'value': 'regular', 'selected': status.mode !== 'transparent' ? '' : null }, [ '显式代理：客户端手动设置 HTTP 代理' ]),
			E('option', { 'value': 'transparent', 'selected': status.mode === 'transparent' ? '' : null }, [ '透明代理：自动接管局域网 80/443' ])
		]);
		this.portInput = E('input', {
			'class': 'cbi-input-text',
			'type': 'number',
			'min': '1024',
			'max': '65535',
			'value': String(status.listen_port || 8088)
		});
		this.httpsCheck = E('input', {
			'type': 'checkbox',
			'checked': status.https_decrypt ? '' : null
		});
		this.insecureCheck = E('input', {
			'type': 'checkbox',
			'checked': status.ssl_insecure ? '' : null
		});

		dom.content(this.formBox, [
			E('h3', {}, [ '代理设置' ]),
			E('div', { 'class': 'cbi-section-node' }, [
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, [ '工作模式' ]),
					E('div', { 'class': 'cbi-value-field' }, [ this.modeSelect ])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, [ '监听端口' ]),
					E('div', { 'class': 'cbi-value-field' }, [
						this.portInput,
						E('div', { 'class': 'cbi-value-description' }, [ '显式代理时，客户端把 HTTP/HTTPS 代理指到路由器的这个端口。' ])
					])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, [ '解密 HTTPS' ]),
					E('div', { 'class': 'cbi-value-field' }, [
						this.httpsCheck,
						E('div', { 'class': 'cbi-value-description' }, [ '关闭后，443 端口只做隧道转发，页面上看不到 HTTPS 内容。' ])
					])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, [ '忽略上游证书错误' ]),
					E('div', { 'class': 'cbi-value-field' }, [
						this.insecureCheck,
						E('div', { 'class': 'cbi-value-description' }, [ '仅在访问自签名测试站点时打开。' ])
					])
				]),
				E('div', { 'style': 'margin-top:8px;' }, [
					E('button', {
						'class': 'btn cbi-button cbi-button-save',
						'click': ui.createHandlerFn(this, 'handleApply')
					}, [ '保存并应用' ])
				])
			])
		]);
	},

	paintCa: function(status) {
		dom.content(this.caBox, [
			E('h3', {}, [ 'CA 证书' ]),
			E('div', { 'class': 'cbi-section-node' }, [
				E('p', {}, [
					status.ca_ready
						? ('SHA-256 指纹：' + (status.ca_fingerprint || '已生成'))
						: '证书会在第一次启动代理时生成。'
				]),
				E('p', {}, [ '把证书安装到需要抓包的手机或电脑，并设为信任。未安装时，HTTPS 页面会提示证书错误。' ]),
				E('button', {
					'class': 'btn cbi-button cbi-button-action',
					'click': ui.createHandlerFn(this, 'handleCa'),
					'disabled': status.ca_ready ? null : ''
				}, [ '下载 CA 证书' ])
			])
		]);
	},

	refreshFlows: function() {
		var self = this;
		return callCtl([ 'flows' ]).then(function(data) {
			self.paintFlows(data.flows || []);
		});
	},

	paintFlows: function(flows) {
		var self = this;
		var rows = [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, [ '时间' ]),
				E('th', { 'class': 'th' }, [ '客户端' ]),
				E('th', { 'class': 'th' }, [ '方法' ]),
				E('th', { 'class': 'th' }, [ '主机' ]),
				E('th', { 'class': 'th' }, [ '路径' ]),
				E('th', { 'class': 'th' }, [ '状态' ]),
				E('th', { 'class': 'th' }, [ '大小' ])
			])
		];

		if (!flows.length) {
			rows.push(E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td', 'colspan': 7 }, [ '还没有抓到请求。启动代理后，让客户端走这个代理并访问网页。' ])
			]));
		}

		flows.slice(0, 100).forEach(function(flow) {
			rows.push(E('tr', {
				'class': 'tr',
				'style': 'cursor:pointer;',
				'click': ui.createHandlerFn(self, 'handleFlow', flow.id)
			}, [
				E('td', { 'class': 'td' }, [ fmtTime(flow.time) ]),
				E('td', { 'class': 'td' }, [ flow.client || '--' ]),
				E('td', { 'class': 'td' }, [ flow.method || '' ]),
				E('td', { 'class': 'td' }, [ (flow.scheme || '') + '://' + (flow.host || '') ]),
				E('td', { 'class': 'td' }, [ flow.path || '' ]),
				E('td', { 'class': 'td' }, [ flow.error ? flow.error : String(flow.status || '') ]),
				E('td', { 'class': 'td' }, [ String(flow.resp_len || 0) ])
			]));
		});

		dom.content(this.flowBox, [
			E('h3', {}, [ '最近请求' ]),
			E('table', { 'class': 'table' }, rows)
		]);
	},

	paintDetail: function(flow) {
		function headerBlock(title, headers) {
			var lines = (headers || []).map(function(pair) {
				return pair[0] + ': ' + pair[1];
			}).join('\n');
			return E('div', { 'style': 'margin-top:8px;' }, [
				E('strong', {}, [ title ]),
				E('pre', { 'style': 'white-space:pre-wrap;max-height:180px;overflow:auto;' }, [ lines || '（无）' ])
			]);
		}

		dom.content(this.detailBox, [
			E('h3', {}, [ '请求详情' ]),
			E('div', { 'class': 'cbi-section-node' }, [
				E('div', {}, [ flow.method + ' ' + (flow.url || '') ]),
				E('div', {}, [ '状态：' + (flow.status || '--') + ' ' + (flow.reason || '') ]),
				headerBlock('请求头', flow.request_headers),
				E('strong', {}, [ '请求正文' + (flow.request_truncated ? '（已截断）' : '') ]),
				E('pre', { 'style': 'white-space:pre-wrap;max-height:180px;overflow:auto;' }, [ flow.request_body || '（空）' ]),
				headerBlock('响应头', flow.response_headers),
				E('strong', {}, [ '响应正文' + (flow.response_truncated ? '（已截断）' : '') ]),
				E('pre', { 'style': 'white-space:pre-wrap;max-height:240px;overflow:auto;' }, [ flow.response_body || '（空）' ])
			])
		]);
	},

	handleStart: function() {
		var self = this;
		return callCtl([ 'start' ]).then(function(status) {
			self.status = status;
			self.paint(status);
			ui.addNotification(null, E('p', {}, [ '代理已启动：' + status.proxy ]), 'info');
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, [ err.message ]), 'danger');
		});
	},

	handleStop: function() {
		var self = this;
		return callCtl([ 'stop' ]).then(function(status) {
			self.status = status;
			self.paint(status);
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, [ err.message ]), 'danger');
		});
	},

	handleApply: function() {
		var self = this;
		var args = [
			'apply',
			this.modeSelect.value,
			this.portInput.value,
			this.httpsCheck.checked ? '1' : '0',
			this.insecureCheck.checked ? '1' : '0'
		];
		return callCtl(args).then(function(status) {
			self.status = status;
			self.paint(status);
			ui.addNotification(null, E('p', {}, [ '设置已保存' ]), 'info');
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, [ err.message ]), 'danger');
		});
	},

	handleClear: function() {
		var self = this;
		return callCtl([ 'clear' ]).then(function() {
			return self.refreshFlows();
		}).then(function() {
			dom.content(self.detailBox, []);
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, [ err.message ]), 'danger');
		});
	},

	handleCa: function() {
		return callCtl([ 'ca' ]).then(function(data) {
			downloadText('mitmproxy-ca-cert.pem', data.pem);
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, [ err.message ]), 'danger');
		});
	},

	handleFlow: function(flowId) {
		var self = this;
		return callCtl([ 'flow', flowId ]).then(function(data) {
			self.paintDetail(data.flow);
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, [ err.message ]), 'danger');
		});
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
