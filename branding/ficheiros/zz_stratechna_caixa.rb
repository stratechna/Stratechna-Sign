# frozen_string_literal: true

# Stratechna Sign (30-11-2026): entrar com a palavra-passe da caixa de correio.
#
# Regra do Vítor (30-11): todas as apps do Orbit herdam as credenciais estabelecidas uma única vez — a da
# caixa. Igual ao Docs e ao Chat (Stratechna-Docs/branding/stratechna_caixa.py, Stratechna-Chat/marca/
# stratechna_caixa.py): quando a palavra-passe do Sign não serve, confirma-se no IMAP do BDS ou, se o domínio
# tem o correio num fornecedor conhecido (Zoho, iCloud, Fastmail — pelo MX), no IMAP desse fornecedor; se a
# caixa a aceitar, grava-se no Sign e a partir daí entra-se como sempre. Se a pessoa mudar a palavra-passe da
# caixa, a nova volta a passar por aqui e substitui a antiga.
#
# O servidor do Sign (stratechna-apps) não está na rede privada: liga-se ao IP público do BDS, mas o
# certificado verifica-se pelo nome StratechnaHostingBDS contra o certificado fixado (bds-mail.crt).
# Só para contas que JÁ existem e não estão arquivadas (nunca cria contas). No máximo 5 confirmações no correio
# por pessoa a cada 10 minutos; o bloqueio do Devise (:lockable) continua a contar as falhas.
# Desliga-se com SIGN_ENTRADA_CAIXA=0.
require 'net/imap'
require 'openssl'
require 'resolv'

module StratechnaCaixa
  BDS_IP = ENV.fetch('SIGN_ENTRADA_CAIXA_HOST', '49.13.85.31')
  BDS_PORTA = Integer(ENV.fetch('SIGN_ENTRADA_CAIXA_PORTA', '993'))
  BDS_NOME = 'StratechnaHostingBDS'
  CERT = File.expand_path('stratechna_bds-mail.crt', __dir__)

  # (sufixos do MX, IMAP do fornecedor) — o mesmo quadro do Orbit (orbit/interface/calendario.py::FORNECEDORES)
  FORNECEDORES = [
    [%w[zoho.eu], ['imap.zoho.eu', 993]], [%w[zoho.com], ['imap.zoho.com', 993]], [%w[zoho.in], ['imap.zoho.in', 993]],
    [%w[icloud.com me.com], ['imap.mail.me.com', 993]], [%w[messagingengine.com], ['imap.fastmail.com', 993]]
  ].freeze

  # Liga ao IP do BDS mas verifica o certificado pelo nome (não há DNS para StratechnaHostingBDS).
  class ImapBds < Net::IMAP
    private

    def tcp_socket(_host, port)
      super(BDS_IP, port)
    end
  end

  module_function

  def entrar(classe, host, porta, ssl, endereco, pwd)
    imap = classe.new(host, port: porta, ssl:, open_timeout: 10, idle_response_timeout: 10)
    imap.login(endereco, pwd)
    true
  rescue Net::IMAP::NoResponseError, Net::IMAP::BadResponseError
    false
  rescue StandardError => e
    Rails.logger.warn("stratechna_caixa: IMAP indisponível (#{e.class})")
    false
  ensure
    begin
      imap&.logout
      imap&.disconnect
    rescue StandardError
      nil
    end
  end

  def bds_aceita(endereco, pwd)
    entrar(ImapBds, BDS_NOME, BDS_PORTA, { ca_file: CERT, verify_mode: OpenSSL::SSL::VERIFY_PEER }, endereco, pwd)
  end

  def imap_de_fora(endereco)
    dominio = endereco.split('@').last.to_s.downcase
    mx = Rails.cache.fetch("stratechna_caixa:mx:#{dominio}", expires_in: 1.day) do
      Resolv::DNS.open { |d| d.timeouts = 3; d.getresources(dominio, Resolv::DNS::Resource::IN::MX).map { |r| r.exchange.to_s.downcase } }
    rescue StandardError
      []
    end
    FORNECEDORES.each do |sufixos, imap|
      return imap if mx.any? { |h| sufixos.any? { |s| h == s || h.end_with?(".#{s}") } }
    end
    nil
  end

  def fora_aceita(endereco, pwd)
    imap = imap_de_fora(endereco)
    return false unless imap

    entrar(Net::IMAP, imap[0], imap[1], { verify_mode: OpenSSL::SSL::VERIFY_PEER }, endereco, pwd)
  end

  def caixa_aceita(endereco, pwd)
    bds_aceita(endereco, pwd) || fora_aceita(endereco, pwd)
  end

  module Utilizador
    def valid_password?(password)
      return true if super
      return false if ENV['SIGN_ENTRADA_CAIXA'] == '0'
      return false unless persisted? && archived_at.nil? && password.is_a?(String)
      return false if password.empty? || password.length > 128 || !email.to_s.include?('@')

      chave = "stratechna_caixa:tentativas:#{id}"
      n = Rails.cache.read(chave).to_i
      return false if n >= 5

      Rails.cache.write(chave, n + 1, expires_in: 10.minutes)
      return false unless StratechnaCaixa.caixa_aceita(email.downcase, password)

      self.password = password
      save!(validate: false)
      Rails.cache.delete(chave)
      Rails.logger.info("stratechna_caixa: palavra-passe do Sign gravada a partir da caixa (utilizador #{id})")
      true
    rescue StandardError => e
      Rails.logger.warn("stratechna_caixa: falhou (#{e.class})")
      false
    end
  end
end

Rails.application.config.to_prepare do
  User.prepend(StratechnaCaixa::Utilizador) unless User < StratechnaCaixa::Utilizador
end
