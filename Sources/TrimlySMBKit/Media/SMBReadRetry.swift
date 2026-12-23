/// What becomes of a block of a read when its connection is lost.
enum SMBReadRetry {
    /// How far the block had got.
    enum Stage {
        /// Never sent, on a connection that had answered READs before.
        case queued
        /// Waiting for a connection or for its file to be opened, or for a
        /// connection that went down before it had answered any READ.
        case connecting
        /// The same, for a caller that has waited for the whole of a connect and
        /// does not want to wait for another one.
        case connectingOnce
        /// Sent and not answered.
        case sent
    }

    enum Fate {
        case fail
        /// Queue again and spend the block's only retry.
        case retry
        /// Queue again at no cost: the loss had nothing to do with it.
        case keep
    }

    /// Every lost connection either answered a READ or spends a retry of all who
    /// waited for it. So a server that refuses each connect fails them on the
    /// second attempt, instead of being tried until they time out.
    static func fate(after error: SMBError, stage: Stage, isRetry: Bool) -> Fate {
        guard error.isTransient else { return .fail }
        if stage == .queued { return .keep }
        if stage == .connectingOnce, error.code == .timedOut { return .fail }
        return isRetry ? .fail : .retry
    }

    /// How long a READ may stay unanswered before its connection is given up,
    /// for a server that has `limit` seconds to answer a request.
    ///
    /// `lead` is how much later the latest READ was sent that has been answered.
    /// A clear lead shows that the link works and only this file is slow, because
    /// of a sleeping disk or a bad sector. Reconnecting would cost all the others,
    /// so both attempts are waited out on the same connection. Half the limit,
    /// because replies slightly out of order are normal on a slow link.
    static func patience(_ limit: Double, overtakenBy lead: Double, isRetry: Bool) -> Double {
        lead >= limit / 2 && !isRetry ? 2 * limit : limit
    }
}
